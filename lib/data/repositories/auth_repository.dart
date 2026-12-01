import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_auth/firebase_auth.dart';
import '../../core/errors/app_exceptions.dart';
import '../../core/utils/id_generator.dart';
import '../models/user_session.dart';
import '../models/business_profile.dart';
import '../services/session_service.dart';
import '../services/cloud_sync_service.dart';
import '../services/otp_service.dart';
import '../services/email_otp_service.dart';
import '../database/database_helper.dart';

class AuthRepository {
  final FirebaseAuth? _firebaseAuth;
  final SessionService _sessionService;
  final CloudSyncService _cloudSync;
  final OtpService _otpService;
  final EmailOtpService _emailOtpService;

  String? _lastVerificationId;

  AuthRepository({
    FirebaseAuth? firebaseAuth,
    SessionService? sessionService,
    CloudSyncService? cloudSync,
    OtpService? otpService,
    EmailOtpService? emailOtpService,
  })  : _firebaseAuth = firebaseAuth,
        _sessionService = sessionService ?? SessionService(),
        _cloudSync = cloudSync ?? CloudSyncService(),
        _otpService = otpService ?? OtpService(firebaseAuth: firebaseAuth),
        _emailOtpService = emailOtpService ?? EmailOtpService();

  FirebaseAuth? get _auth {
    if (_firebaseAuth != null) return _firebaseAuth;
    try {
      if (Firebase.apps.isNotEmpty) {
        return FirebaseAuth.instance;
      }
    } catch (_) {}
    return null;
  }

  UserSession? get currentUser => _sessionService.currentUser;
  bool get isLoggedIn => _sessionService.isLoggedIn;
  bool get isOnboardingDone => _sessionService.isOnboardingDone;
  bool get isBusinessSetupDone => _sessionService.isBusinessSetupDone;
  String? get currentVerificationId => _lastVerificationId;

  @visibleForTesting
  OtpService get otpService => _otpService;

  @visibleForTesting
  EmailOtpService get emailOtpService => _emailOtpService;

  String _normalizeMobile(String mobile) {
    String cleaned = mobile.replaceAll(RegExp(r'\D'), '');
    if (cleaned.startsWith('91') && cleaned.length == 12) {
      cleaned = cleaned.substring(2);
    } else if (cleaned.startsWith('0') && cleaned.length == 11) {
      cleaned = cleaned.substring(1);
    }
    return cleaned;
  }

  String _normalizeEmail(String email) {
    return EmailOtpService.normalizeEmail(email);
  }

  /// Checks if an account exists for this verified [identifier] under [authMethod].
  Future<bool> checkAccountExists(
    String identifier, {
    AuthMethod authMethod = AuthMethod.mobile,
  }) async {
    if (authMethod == AuthMethod.email) {
      final cleanEmail = _normalizeEmail(identifier);
      if (!EmailOtpService.isValidEmail(cleanEmail)) return false;
      return _cloudSync.isAccountRegistered(cleanEmail,
          method: AuthMethod.email);
    }
    final clean = _normalizeMobile(identifier);
    if (clean.length != 10) return false;
    return _cloudSync.isAccountRegistered(clean, method: AuthMethod.mobile);
  }

  /// Pre-registers / stages account information before sending OTP.
  /// Never creates an active account before OTP verification succeeds.
  Future<void> preRegisterAccount({
    required String mobile,
    required String ownerName,
    required String businessName,
    String? email,
    String? businessType,
    AuthMethod authMethod = AuthMethod.mobile,
  }) async {
    final cleanMobile = _normalizeMobile(mobile);
    final cleanEmail = email != null ? _normalizeEmail(email) : '';

    if (authMethod == AuthMethod.mobile) {
      if (cleanMobile.length != 10) {
        throw ValidationException(
            'Please enter a valid 10-digit mobile number.');
      }
      final exists = await checkAccountExists(
        cleanMobile,
        authMethod: AuthMethod.mobile,
      );
      if (exists) {
        throw AuthException(
            'An account already exists for this number. Please log in instead.');
      }
      if (cleanEmail.isNotEmpty) {
        if (!EmailOtpService.isValidEmail(cleanEmail)) {
          throw ValidationException('Please enter a valid email address.');
        }
        final emailExists = await checkAccountExists(
          cleanEmail,
          authMethod: AuthMethod.email,
        );
        if (emailExists) {
          throw AuthException(
              'An account already exists for this email. Please log in instead.');
        }
      }
    } else {
      if (!EmailOtpService.isValidEmail(cleanEmail)) {
        throw ValidationException('Please enter a valid email address.');
      }
      final exists = await checkAccountExists(
        cleanEmail,
        authMethod: AuthMethod.email,
      );
      if (exists) {
        throw AuthException(
            'An account already exists for this email. Please log in instead.');
      }
      if (cleanMobile.isNotEmpty) {
        if (cleanMobile.length != 10) {
          throw ValidationException(
              'Please enter a valid 10-digit mobile number.');
        }
        final mobileExists = await checkAccountExists(
          cleanMobile,
          authMethod: AuthMethod.mobile,
        );
        if (mobileExists) {
          throw AuthException(
              'An account already exists for this number. Please log in instead.');
        }
      }
    }

    await _cloudSync.preRegisterPendingAccount(
      mobile: cleanMobile,
      ownerName: ownerName,
      businessName: businessName,
      email: cleanEmail.isNotEmpty ? cleanEmail : null,
      businessType: businessType,
      authMethod: authMethod,
    );
  }

  /// Sends a real OTP to the provided mobile number (SMS) or email address (Email OTP).
  /// Enforces that Login fails if the user does NOT exist, and Create Account fails if the user ALREADY exists.
  Future<String> sendOtp(
    String contact, {
    AuthMethod authMethod = AuthMethod.mobile,
    bool isNewAccount = false,
    bool forceResend = false,
    void Function(String verificationId)? onCodeSent,
    void Function(String error)? onError,
  }) async {
    final String cleanContact;
    if (authMethod == AuthMethod.email) {
      cleanContact = _normalizeEmail(contact);
      if (!EmailOtpService.isValidEmail(cleanContact)) {
        throw ValidationException('Please enter a valid email address.');
      }
    } else {
      cleanContact = _normalizeMobile(contact);
      if (cleanContact.length != 10) {
        throw ValidationException(
            'Please enter a valid 10-digit mobile number.');
      }
    }

    // 1. FLOW INTEGRITY: Enforce account existence check BEFORE sending OTP
    final exists = await checkAccountExists(
      cleanContact,
      authMethod: authMethod,
    );
    if (!isNewAccount) {
      // LOGIN: Account MUST exist. Unregistered users MUST NOT receive OTP or reach OTP screen!
      if (!exists) {
        throw AuthException(
            'Account not found. Please create an account first.');
      }
    } else {
      // CREATE ACCOUNT: Account MUST NOT already exist
      if (exists) {
        throw AuthException(
          authMethod == AuthMethod.email
              ? 'An account already exists for this email. Please log in instead.'
              : 'An account already exists for this number. Please log in instead.',
        );
      }
    }

    // 2. Dispatch OTP via the selected verification service (strictly separated)
    try {
      final vid = authMethod == AuthMethod.email
          ? await _emailOtpService.sendEmailOtp(
              email: cleanContact,
              isNewAccount: isNewAccount,
              forceResend: forceResend,
              onCodeSent: onCodeSent,
              onError: onError,
            )
          : await _otpService.sendOtp(
              mobile: cleanContact,
              forceResend: forceResend,
              onCodeSent: onCodeSent,
              onError: onError,
            );
      _lastVerificationId = vid;
      return vid;
    } on AuthException {
      rethrow;
    } catch (e) {
      final message = _mapError(e);
      onError?.call(message);
      throw AuthException(message);
    }
  }

  /// Verifies the entered 6-digit OTP and establishes the authenticated user session.
  /// Strict verification: Never hardcodes OTP, never bypasses verification, never creates account before OTP passes.
  Future<UserSession> verifyOtpAndLogin({
    required String mobile,
    required String otp,
    String? email,
    AuthMethod authMethod = AuthMethod.mobile,
    bool isNewAccount = false,
    String? verificationId,
    String? ownerName,
    String? businessName,
    String? businessType,
  }) async {
    final cleanOtp = otp.trim();
    if (cleanOtp.length != 6 || int.tryParse(cleanOtp) == null) {
      throw ValidationException('Please enter the complete 6-digit OTP.');
    }

    final cleanMobile = _normalizeMobile(mobile);
    final cleanEmail = email != null ? _normalizeEmail(email) : '';

    if (authMethod == AuthMethod.mobile && cleanMobile.length != 10) {
      throw ValidationException('Please enter a valid 10-digit mobile number.');
    }
    if (authMethod == AuthMethod.email &&
        !EmailOtpService.isValidEmail(cleanEmail)) {
      throw ValidationException('Please enter a valid email address.');
    }

    // 1. Verify OTP using the matching verification service BEFORE creating/restoring account
    final effectiveVerId = verificationId ?? _lastVerificationId;
    if (authMethod == AuthMethod.email) {
      await _emailOtpService.verifyEmailOtp(
        email: cleanEmail,
        otp: cleanOtp,
        verificationId: effectiveVerId,
      );
    } else {
      await _otpService.verifyOtp(
        mobile: cleanMobile,
        otp: cleanOtp,
        verificationId: effectiveVerId,
      );
    }

    // 2. Enforce Flow Integrity Based on Registration Status
    final primaryContact =
        authMethod == AuthMethod.email ? cleanEmail : cleanMobile;
    final exists = await checkAccountExists(
      primaryContact,
      authMethod: authMethod,
    );
    if (!isNewAccount && !exists) {
      throw AuthException('Account not found. Please create an account first.');
    }
    if (isNewAccount && exists) {
      throw AuthException(
        authMethod == AuthMethod.email
            ? 'An account already exists for this email. Please log in instead.'
            : 'An account already exists for this number. Please log in instead.',
      );
    }

    // 3. Resolve user UID and session details (preserving existing UID on login)
    String uid = '';
    if (authMethod == AuthMethod.email) {
      final existingUid = await _cloudSync.getUidForEmail(cleanEmail);
      uid = (existingUid != null && existingUid.isNotEmpty)
          ? existingUid
          : 'usr_${IdGenerator.generateId()}';
    } else {
      final authInstance = _auth;
      if (authInstance?.currentUser != null) {
        uid = authInstance!.currentUser!.uid;
      } else {
        final existingUid = await _cloudSync.getUidForMobile(cleanMobile);
        uid = (existingUid != null && existingUid.isNotEmpty)
            ? existingUid
            : 'usr_${IdGenerator.generateId()}';
      }
    }

    Map<String, dynamic>? profile;
    if (authMethod == AuthMethod.email) {
      profile = !isNewAccount
          ? (await _cloudSync.getAccountProfile(uid) ??
              await _cloudSync.getAccountProfileByEmail(cleanEmail))
          : await _cloudSync.getAccountProfileByEmail(cleanEmail);
    } else {
      profile = !isNewAccount
          ? (await _cloudSync.getAccountProfile(uid) ??
              await _cloudSync.getAccountProfileByMobile(cleanMobile))
          : await _cloudSync.getAccountProfileByMobile(cleanMobile);
    }

    final resolvedOwner = (ownerName != null && ownerName.isNotEmpty)
        ? ownerName
        : (profile?['ownerName'] ?? 'Store Owner');
    final resolvedBusiness = (businessName != null && businessName.isNotEmpty)
        ? businessName
        : (profile?['businessName'] ?? 'SCANZO Store');
    final resolvedMobile =
        cleanMobile.isNotEmpty ? cleanMobile : (profile?['mobile'] ?? '');
    final resolvedEmail =
        cleanEmail.isNotEmpty ? cleanEmail : (profile?['email'] as String?);

    final session = UserSession(
      id: uid,
      ownerName: resolvedOwner,
      businessName: resolvedBusiness,
      mobile: resolvedMobile,
      email: resolvedEmail,
      authMethod: authMethod,
      createdAt: DateTime.now(),
      updatedAt: DateTime.now(),
    );

    // Persist session
    await _sessionService.saveSession(session);

    // Register in persistent cloud registry (only after OTP verification!)
    await _cloudSync.registerAccount(
      uid: session.id,
      mobile: resolvedMobile,
      ownerName: resolvedOwner,
      businessName: resolvedBusiness,
      email: resolvedEmail,
      authMethod: authMethod,
    );

    // Scope active database to this user UID
    await DatabaseHelper().setActiveUserId(session.id);

    // If new account, ensure initial business profile is created with selected shop type
    if (isNewAccount && DatabaseHelper().businessProfile == null) {
      final initialStore = BusinessProfile(
        id: 'store_${DateTime.now().millisecondsSinceEpoch % 10000}',
        userId: session.id,
        businessName: resolvedBusiness,
        ownerName: resolvedOwner,
        mobile: resolvedMobile,
        email: resolvedEmail,
        address: 'Main Store',
        city: 'City',
        state: 'State',
        pincode: '000000',
        shopTypeId: (businessType ?? profile?['businessType'] ?? 'retail')
            .toLowerCase()
            .replaceAll(' ', '_'),
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );
      await DatabaseHelper().saveBusinessProfile(initialStore);
    }

    return session;
  }

  /// Restores session on app startup by checking saved session or Firebase currentUser.
  Future<bool> restoreSessionOnStartup() async {
    final localUser = _sessionService.currentUser;
    if (localUser != null && localUser.id.isNotEmpty) {
      final hasProfile = await _cloudSync.hasAccountProfile(localUser.id);
      if (hasProfile) {
        await DatabaseHelper().setActiveUserId(localUser.id);
        return true;
      }
    }

    final authInstance = _auth;
    final firebaseUser = authInstance?.currentUser;

    if (firebaseUser != null) {
      final uid = firebaseUser.uid;
      final hasProfile = await _cloudSync.hasAccountProfile(uid);

      if (hasProfile) {
        final profile = await _cloudSync.getAccountProfile(uid);
        final cleanMobile = _normalizeMobile(
            firebaseUser.phoneNumber ?? profile?['mobile'] ?? '');
        final session = UserSession(
          id: uid,
          ownerName: profile?['ownerName'] ?? 'Store Owner',
          businessName: profile?['businessName'] ?? 'SCANZO Store',
          mobile: cleanMobile,
          email: profile?['email'],
          authMethod: profile?['authMethod'] == 'email'
              ? AuthMethod.email
              : AuthMethod.mobile,
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        );

        await _sessionService.saveSession(session);
        await DatabaseHelper().setActiveUserId(uid);
        return true;
      }
    }

    if (authInstance != null && firebaseUser == null) {
      await _sessionService.logout();
      await DatabaseHelper().setActiveUserId('');
    }
    return false;
  }

  Future<void> completeOnboarding() async {
    await _sessionService.markOnboardingCompleted();
  }

  Future<void> completeBusinessSetup() async {
    await _sessionService.markBusinessSetupCompleted();
  }

  Future<void> logout() async {
    try {
      await _auth?.signOut();
    } catch (_) {}
    await _sessionService.logout();
    await DatabaseHelper().setActiveUserId('');
  }

  String _mapError(dynamic error) {
    String code = '';
    if (error is FirebaseAuthException) {
      code = error.code.toLowerCase().trim();
    } else {
      final str = error.toString().toLowerCase();
      final match =
          RegExp(r'(?:firebase_auth\/|auth\/)([a-z0-9\-]+)').firstMatch(str);
      if (match != null) {
        code = match.group(1)!;
      }
    }

    switch (code) {
      case 'invalid-phone-number':
        return 'Please enter a valid 10-digit mobile number.';
      case 'too-many-requests':
        return 'Too many attempts. Please wait and try again.';
      case 'invalid-verification-code':
        return 'Invalid OTP. Please check the code and try again.';
      case 'session-expired':
        return 'OTP expired. Please request a new OTP.';
      case 'network-request-failed':
        return 'Network error. Please check your internet connection and try again.';
      case 'quota-exceeded':
      case 'billing-not-enabled':
        return 'SMS quota reached for today. Please try again later or contact support.';
      case 'captcha-check-failed':
        return 'reCAPTCHA verification failed. Please refresh and try again.';
      case 'unauthorized-domain':
        return 'Deployment domain is not authorized for Firebase Authentication. Please add the domain in Firebase Console.';
      case 'operation-not-allowed':
        return 'Phone sign-in is disabled in Firebase Console. Please enable it.';
      case 'invalid-app-credential':
      case 'missing-app-credential':
        return 'Verification check failed. Please refresh and try again.';
      case 'invalid-api-key':
      case 'api-key-not-valid':
        return 'Authentication configuration error. Please contact support.';
      default:
        return 'Unable to send OTP. Please try again.';
    }
  }
}
