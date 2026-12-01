import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:firebase_auth/firebase_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../firebase_options.dart';
import '../models/user_session.dart';

/// Service responsible for permanent account persistence, cloud synchronization,
/// and user-data isolation keyed strictly by user UID.
class CloudSyncService {
  static final CloudSyncService _instance = CloudSyncService._internal();
  factory CloudSyncService() => _instance;
  CloudSyncService._internal();

  /// Normalized mobile number key for registry lookups
  static String _normalizeMobile(String mobile) {
    String cleaned = mobile.replaceAll(RegExp(r'\D'), '');
    if (cleaned.startsWith('91') && cleaned.length == 12) {
      cleaned = cleaned.substring(2);
    } else if (cleaned.startsWith('0') && cleaned.length == 11) {
      cleaned = cleaned.substring(1);
    }
    return cleaned;
  }

  /// Normalized email address key for registry lookups
  static String _normalizeEmail(String email) {
    return email.trim().toLowerCase();
  }

  static String _emailRegistryKey(String cleanEmail) => 'email:$cleanEmail';

  /// Checks if a verified account exists for the given [identifier] and [method].
  Future<bool> isAccountRegistered(
    String identifier, {
    AuthMethod method = AuthMethod.mobile,
  }) async {
    if (method == AuthMethod.email) {
      return isEmailRegistered(identifier);
    }
    final clean = _normalizeMobile(identifier);
    if (clean.length != 10) return false;

    final prefs = await SharedPreferences.getInstance();
    // 1. Check local persistent cloud registry index
    final registryJson = prefs.getString('cloud_account_registry');
    if (registryJson != null && registryJson.isNotEmpty) {
      try {
        final Map<String, dynamic> registry = jsonDecode(registryJson);
        if (registry.containsKey(clean)) {
          return true;
        }
      } catch (_) {}
    }

    // 2. Check individual account flag
    final accountFlag = prefs.getString('account_registered_$clean');
    if (accountFlag != null && accountFlag.isNotEmpty) {
      return true;
    }

    // 3. Check if any legacy store exists with this mobile number
    final storesStr = prefs.getString('db_stores');
    if (storesStr != null && storesStr.isNotEmpty) {
      try {
        final List list = jsonDecode(storesStr);
        for (var item in list) {
          final storeMobile = _normalizeMobile(item['mobile'] ?? '');
          if (storeMobile == clean) {
            return true;
          }
        }
      } catch (_) {}
    }

    return false;
  }

  /// Checks if a verified email account exists for [email].
  Future<bool> isEmailRegistered(String email) async {
    final cleanEmail = _normalizeEmail(email);
    if (cleanEmail.isEmpty || !cleanEmail.contains('@')) return false;

    final prefs = await SharedPreferences.getInstance();
    final registryJson = prefs.getString('cloud_account_registry');
    if (registryJson != null && registryJson.isNotEmpty) {
      try {
        final Map<String, dynamic> registry = jsonDecode(registryJson);
        final key = _emailRegistryKey(cleanEmail);
        if (registry.containsKey(key) || registry.containsKey(cleanEmail)) {
          return true;
        }
      } catch (_) {}
    }

    final emailFlag = prefs.getString('account_registered_email_$cleanEmail');
    if (emailFlag != null && emailFlag.isNotEmpty) {
      return true;
    }

    return false;
  }

  /// Registers or updates a verified account permanently in the cloud registry.
  /// Preserves existing verified mobile/email markers and creation timestamp.
  Future<void> registerAccount({
    required String uid,
    required String mobile,
    required String ownerName,
    required String businessName,
    String? email,
    AuthMethod authMethod = AuthMethod.mobile,
  }) async {
    final cleanMobile = _normalizeMobile(mobile);
    final cleanEmail = email != null ? _normalizeEmail(email) : '';
    final prefs = await SharedPreferences.getInstance();

    final existingProfile = await getAccountProfile(uid);
    final existingVerifiedMobile =
        existingProfile?['verifiedMobile'] as String?;
    final existingVerifiedEmail = existingProfile?['verifiedEmail'] as String?;

    final String? verifiedMobile =
        authMethod == AuthMethod.mobile && cleanMobile.length == 10
            ? cleanMobile
            : existingVerifiedMobile;
    final String? verifiedEmail =
        authMethod == AuthMethod.email && cleanEmail.isNotEmpty
            ? cleanEmail
            : existingVerifiedEmail;

    final accountData = {
      'uid': uid,
      'mobile': cleanMobile,
      'ownerName': ownerName,
      'businessName': businessName,
      'email': cleanEmail.isNotEmpty ? cleanEmail : existingProfile?['email'],
      'authMethod': existingProfile?['authMethod'] ?? authMethod.name,
      'verifiedMobile': verifiedMobile,
      'verifiedEmail': verifiedEmail,
      'createdAt':
          existingProfile?['createdAt'] ?? DateTime.now().toIso8601String(),
      'updatedAt': DateTime.now().toIso8601String(),
    };

    // Update global registry
    Map<String, dynamic> registry = {};
    final registryJson = prefs.getString('cloud_account_registry');
    if (registryJson != null && registryJson.isNotEmpty) {
      try {
        registry = jsonDecode(registryJson);
      } catch (_) {}
    }

    registry[uid] = accountData;

    if (verifiedMobile != null && verifiedMobile.length == 10) {
      registry[verifiedMobile] = accountData;
      await prefs.setString('account_registered_$verifiedMobile', uid);
    }

    if (verifiedEmail != null && verifiedEmail.isNotEmpty) {
      registry[_emailRegistryKey(verifiedEmail)] = accountData;
      await prefs.setString('account_registered_email_$verifiedEmail', uid);
    }

    await prefs.setString('cloud_account_registry', jsonEncode(registry));
    await prefs.setString('account_profile_$uid', jsonEncode(accountData));
  }

  /// Pre-registers a pending account before OTP dispatch (never active until OTP verification succeeds).
  Future<void> preRegisterPendingAccount({
    required String mobile,
    required String ownerName,
    required String businessName,
    String? email,
    String? businessType,
    AuthMethod authMethod = AuthMethod.mobile,
  }) async {
    final cleanMobile = _normalizeMobile(mobile);
    final cleanEmail = email != null ? _normalizeEmail(email) : '';
    final prefs = await SharedPreferences.getInstance();
    final pendingData = {
      'mobile': cleanMobile,
      'ownerName': ownerName,
      'businessName': businessName,
      'email': cleanEmail.isNotEmpty ? cleanEmail : null,
      'businessType': businessType,
      'authMethod': authMethod.name,
      'createdAt': DateTime.now().toIso8601String(),
    };
    if (authMethod == AuthMethod.email && cleanEmail.isNotEmpty) {
      await prefs.setString(
          'pending_account_email_$cleanEmail', jsonEncode(pendingData));
    } else if (cleanMobile.isNotEmpty) {
      await prefs.setString(
          'pending_account_$cleanMobile', jsonEncode(pendingData));
    }
  }

  /// Retrieves the UID registered for this mobile number
  Future<String?> getUidForMobile(String mobile) async {
    final clean = _normalizeMobile(mobile);
    if (clean.length != 10) return null;
    final prefs = await SharedPreferences.getInstance();
    final uid = prefs.getString('account_registered_$clean');
    if (uid != null && uid.isNotEmpty) return uid;

    final registryJson = prefs.getString('cloud_account_registry');
    if (registryJson != null && registryJson.isNotEmpty) {
      try {
        final Map<String, dynamic> registry = jsonDecode(registryJson);
        if (registry.containsKey(clean) && registry[clean] is Map) {
          return registry[clean]['uid'] as String?;
        }
      } catch (_) {}
    }
    return null;
  }

  /// Retrieves the UID registered for this verified email address
  Future<String?> getUidForEmail(String email) async {
    final cleanEmail = _normalizeEmail(email);
    if (cleanEmail.isEmpty) return null;
    final prefs = await SharedPreferences.getInstance();
    final uid = prefs.getString('account_registered_email_$cleanEmail');
    if (uid != null && uid.isNotEmpty) return uid;

    final registryJson = prefs.getString('cloud_account_registry');
    if (registryJson != null && registryJson.isNotEmpty) {
      try {
        final Map<String, dynamic> registry = jsonDecode(registryJson);
        final key = _emailRegistryKey(cleanEmail);
        if (registry.containsKey(key) && registry[key] is Map) {
          return registry[key]['uid'] as String?;
        }
        if (registry.containsKey(cleanEmail) && registry[cleanEmail] is Map) {
          return registry[cleanEmail]['uid'] as String?;
        }
      } catch (_) {}
    }
    return null;
  }

  /// Retrieves account profile directly by mobile number
  Future<Map<String, dynamic>?> getAccountProfileByMobile(String mobile) async {
    final clean = _normalizeMobile(mobile);
    if (clean.isEmpty) return null;
    final prefs = await SharedPreferences.getInstance();
    final registryJson = prefs.getString('cloud_account_registry');
    if (registryJson != null && registryJson.isNotEmpty) {
      try {
        final Map<String, dynamic> registry = jsonDecode(registryJson);
        if (registry.containsKey(clean) && registry[clean] is Map) {
          return registry[clean] as Map<String, dynamic>;
        }
      } catch (_) {}
    }

    final pendingJson = prefs.getString('pending_account_$clean');
    if (pendingJson != null && pendingJson.isNotEmpty) {
      try {
        return jsonDecode(pendingJson) as Map<String, dynamic>;
      } catch (_) {}
    }
    return null;
  }

  /// Retrieves account profile directly by verified email address
  Future<Map<String, dynamic>?> getAccountProfileByEmail(String email) async {
    final cleanEmail = _normalizeEmail(email);
    if (cleanEmail.isEmpty) return null;
    final prefs = await SharedPreferences.getInstance();
    final registryJson = prefs.getString('cloud_account_registry');
    if (registryJson != null && registryJson.isNotEmpty) {
      try {
        final Map<String, dynamic> registry = jsonDecode(registryJson);
        final key = _emailRegistryKey(cleanEmail);
        if (registry.containsKey(key) && registry[key] is Map) {
          return registry[key] as Map<String, dynamic>;
        }
        if (registry.containsKey(cleanEmail) && registry[cleanEmail] is Map) {
          return registry[cleanEmail] as Map<String, dynamic>;
        }
      } catch (_) {}
    }

    final pendingJson = prefs.getString('pending_account_email_$cleanEmail');
    if (pendingJson != null && pendingJson.isNotEmpty) {
      try {
        return jsonDecode(pendingJson) as Map<String, dynamic>;
      } catch (_) {}
    }
    return null;
  }

  /// Checks if a business profile exists for this Firebase UID.
  Future<bool> hasAccountProfile(String uid) async {
    if (uid.isEmpty) return false;
    final prefs = await SharedPreferences.getInstance();

    // Check direct profile
    final profile = prefs.getString('account_profile_$uid');
    if (profile != null && profile.isNotEmpty) return true;

    // Check if user has partition stores
    final storesStr = prefs.getString('db_${uid}_stores');
    if (storesStr != null && storesStr.isNotEmpty) {
      try {
        final List list = jsonDecode(storesStr);
        if (list.isNotEmpty) return true;
      } catch (_) {}
    }

    // Check cloud backup
    final backup = prefs.getString('cloud_backup_$uid');
    if (backup != null && backup.isNotEmpty) return true;

    // Check remote cloud backup
    final remoteData = await restoreUserData(uid);
    if (remoteData != null) return true;

    return false;
  }

  /// Retrieves the account metadata for a specific UID.
  Future<Map<String, dynamic>?> getAccountProfile(String uid) async {
    if (uid.isEmpty) return null;
    final prefs = await SharedPreferences.getInstance();

    final profile = prefs.getString('account_profile_$uid');
    if (profile != null && profile.isNotEmpty) {
      try {
        return jsonDecode(profile) as Map<String, dynamic>;
      } catch (_) {}
    }

    final backup = prefs.getString('cloud_backup_$uid');
    if (backup != null && backup.isNotEmpty) {
      try {
        final map = jsonDecode(backup) as Map<String, dynamic>;
        if (map.containsKey('accountData')) {
          return map['accountData'] as Map<String, dynamic>;
        }
      } catch (_) {}
    }

    return null;
  }

  /// Backs up all user data (stores, products, categories, sales, customers, settings)
  /// associated with this Firebase UID.
  Future<void> backupUserData(String uid, Map<String, dynamic> data) async {
    if (uid.isEmpty) return;

    final prefs = await SharedPreferences.getInstance();
    final serialized = jsonEncode(data);

    // 1. Save to durable cloud backup ledger
    await prefs.setString('cloud_backup_$uid', serialized);

    // 2. Sync to Firebase Cloud Firestore via REST API if authenticated
    try {
      final user = FirebaseAuth.instance.currentUser;
      if (user != null && user.uid == uid) {
        final token = await user.getIdToken();
        if (token != null && token.isNotEmpty) {
          final projectId = DefaultFirebaseOptions.currentPlatform.projectId;
          if (projectId.isNotEmpty && !projectId.contains('placeholder')) {
            final uri = Uri.parse(
              'https://firestore.googleapis.com/v1/projects/$projectId/databases/(default)/documents/scanzo_users/$uid',
            );

            // Firestore REST API document format
            final body = jsonEncode({
              'fields': {
                'backupJson': {'stringValue': serialized},
                'updatedAt': {'stringValue': DateTime.now().toIso8601String()},
                'uid': {'stringValue': uid},
              }
            });

            await http
                .patch(
                  uri,
                  headers: {
                    'Authorization': 'Bearer $token',
                    'Content-Type': 'application/json',
                  },
                  body: body,
                )
                .timeout(const Duration(seconds: 10));
          }
        }
      }
    } catch (e) {
      // Offline or Firestore not provisioned; local durable ledger is safely preserved
      debugPrint('Cloud sync notice: $e');
    }
  }

  /// Restores user data from the cloud backup for this Firebase UID upon login or reinstall.
  Future<Map<String, dynamic>?> restoreUserData(String uid) async {
    if (uid.isEmpty) return null;

    final prefs = await SharedPreferences.getInstance();

    // 1. Try to fetch from Firebase Cloud Firestore REST API if online
    try {
      final user = FirebaseAuth.instance.currentUser;
      if (user != null && user.uid == uid) {
        final token = await user.getIdToken();
        if (token != null && token.isNotEmpty) {
          final projectId = DefaultFirebaseOptions.currentPlatform.projectId;
          if (projectId.isNotEmpty && !projectId.contains('placeholder')) {
            final uri = Uri.parse(
              'https://firestore.googleapis.com/v1/projects/$projectId/databases/(default)/documents/scanzo_users/$uid',
            );

            final response = await http.get(
              uri,
              headers: {
                'Authorization': 'Bearer $token',
                'Content-Type': 'application/json',
              },
            ).timeout(const Duration(seconds: 10));

            if (response.statusCode == 200) {
              final body = jsonDecode(response.body);
              final fields = body['fields'] as Map<String, dynamic>?;
              final backupStr =
                  fields?['backupJson']?['stringValue'] as String?;
              if (backupStr != null && backupStr.isNotEmpty) {
                final cloudMap = jsonDecode(backupStr) as Map<String, dynamic>;
                // Cache locally
                await prefs.setString('cloud_backup_$uid', backupStr);
                return cloudMap;
              }
            }
          }
        }
      }
    } catch (e) {
      debugPrint('Cloud restore remote notice: $e');
    }

    // 2. Fall back to durable local cloud backup ledger
    final backup = prefs.getString('cloud_backup_$uid');
    if (backup != null && backup.isNotEmpty) {
      try {
        return jsonDecode(backup) as Map<String, dynamic>;
      } catch (_) {}
    }

    return null;
  }
}
