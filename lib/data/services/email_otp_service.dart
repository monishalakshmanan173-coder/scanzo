import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:firebase_core/firebase_core.dart';
import '../../core/errors/app_exceptions.dart';
import '../../core/utils/id_generator.dart';

/// Internal representation of a test-only Email OTP session.
class EmailOtpSession {
  final String verificationId;
  final String email;
  final String otp;
  final DateTime createdAt;
  DateTime expiresAt;
  DateTime lastSentAt;
  int attempts;
  bool isUsed;

  EmailOtpSession({
    required this.verificationId,
    required this.email,
    required this.otp,
    required this.createdAt,
    required this.expiresAt,
    required this.lastSentAt,
    this.attempts = 0,
    this.isUsed = false,
  });
}

/// Service managing Email OTP verification completely separate from SMS OTP.
///
/// Production flow (never generates or verifies OTPs on the client):
/// 1. `sendEmailOtp` -> `POST /api/send-email-otp` (server generates cryptographic OTP & emails via Resend)
/// 2. `verifyEmailOtp` -> `POST /api/verify-email-otp` (server verifies signed token, 5-min expiry & 5-attempt limit)
class EmailOtpService {
  static final EmailOtpService _instance = EmailOtpService._internal();
  factory EmailOtpService({http.Client? httpClient}) {
    if (httpClient != null) _instance._httpClient = httpClient;
    return _instance;
  }
  EmailOtpService._internal();

  http.Client? _httpClient;
  http.Client get _http => _httpClient ?? http.Client();

  final Map<String, EmailOtpSession> _testSessions = {};
  final Map<String, DateTime> _lastSentAtByEmail = {};
  final Map<String, String> _remoteVerificationEmails = {};

  /// Explicit flag to allow automated test runs without a live email backend.
  static bool isTestMode = false;

  /// Returns true if currently running in an automated test environment
  /// without an injected HTTP client.
  bool get isInTestEnvironment =>
      _httpClient == null &&
      (isTestMode || (kDebugMode && !kIsWeb && Firebase.apps.isEmpty));

  /// Optional `--dart-define` endpoint overrides. On Flutter Web, defaults to
  /// same-origin Vercel serverless endpoints (`/api/send-email-otp` and
  /// `/api/verify-email-otp`). Never stores API keys or OTP secrets on client.
  static const String _gatewaySendUrlOverride =
      String.fromEnvironment('EMAIL_OTP_GATEWAY_URL', defaultValue: '');
  static const String _gatewayVerifyUrlOverride =
      String.fromEnvironment('EMAIL_OTP_VERIFY_URL', defaultValue: '');

  String get sendEndpointUrl {
    if (_gatewaySendUrlOverride.isNotEmpty) return _gatewaySendUrlOverride;
    if (kIsWeb) return Uri.base.resolve('/api/send-email-otp').toString();
    if (_httpClient != null) return 'https://scanzo.local/api/send-email-otp';
    return '';
  }

  String get verifyEndpointUrl {
    if (_gatewayVerifyUrlOverride.isNotEmpty) return _gatewayVerifyUrlOverride;
    if (_gatewaySendUrlOverride.endsWith('/send-email-otp')) {
      return _gatewaySendUrlOverride.replaceFirst(
        RegExp(r'/send-email-otp$'),
        '/verify-email-otp',
      );
    }
    if (kIsWeb) return Uri.base.resolve('/api/verify-email-otp').toString();
    if (_httpClient != null) return 'https://scanzo.local/api/verify-email-otp';
    return '';
  }

  bool get isEmailOtpConfigured =>
      sendEndpointUrl.isNotEmpty && verifyEndpointUrl.isNotEmpty;

  /// Normalizes email address for consistent lookup and comparison.
  static String normalizeEmail(String email) {
    return email.trim().toLowerCase();
  }

  /// Validates email format.
  static bool isValidEmail(String email) {
    final clean = normalizeEmail(email);
    if (clean.isEmpty) return false;
    return RegExp(r'^[\w\.\+\-]+@([\w\-]+\.)+[\w\-]{2,}$').hasMatch(clean);
  }

  /// Masks email address for safe production debug logging.
  static String maskEmail(String email) {
    final clean = normalizeEmail(email);
    final parts = clean.split('@');
    if (parts.length != 2 || parts[0].isEmpty) return '***';
    final local = parts[0];
    final domain = parts[1];
    final visible = local.length > 2 ? local.substring(0, 2) : local[0];
    return '$visible***@$domain';
  }

  /// Dispatches a 6-digit Email OTP via `/api/send-email-otp`.
  Future<String> sendEmailOtp({
    required String email,
    bool isNewAccount = false,
    bool forceResend = false,
    void Function(String verificationId)? onCodeSent,
    void Function(String error)? onError,
  }) async {
    final clean = normalizeEmail(email);
    if (!isValidEmail(clean)) {
      throw ValidationException('Please enter a valid email address.');
    }

    // 1. Client-side 30-second cooldown guard (server also enforces rate limits)
    final lastSent = _lastSentAtByEmail[clean];
    if (lastSent != null && !forceResend) {
      final elapsedSeconds = DateTime.now().difference(lastSent).inSeconds;
      if (elapsedSeconds < 30) {
        const msg = 'Too many attempts. Please wait and try again.';
        onError?.call(msg);
        throw AuthException(msg);
      }
    }

    // 2. Production / HTTP Gateway dispatch (server generates & emails OTP)
    if (isEmailOtpConfigured) {
      try {
        debugPrint(
            '[Email OTP] Requesting server-side Email OTP for ${maskEmail(clean)}...');
        final response = await _http
            .post(
              Uri.parse(sendEndpointUrl),
              headers: const {'Content-Type': 'application/json'},
              body: jsonEncode({
                'email': clean,
                'purpose': isNewAccount ? 'register' : 'login',
                'app': 'SCANZO',
              }),
            )
            .timeout(const Duration(seconds: 15));

        final serverError = _extractServerError(response.body);

        if (response.statusCode == 429) {
          throw AuthException(
            serverError ?? 'Too many attempts. Please wait and try again.',
          );
        }
        if (response.statusCode == 400) {
          throw ValidationException(
            serverError ?? 'Please enter a valid email address.',
          );
        }
        if (response.statusCode != 200 && response.statusCode != 201) {
          throw AuthException(
            serverError ?? 'Unable to send Email OTP. Please try again.',
          );
        }

        String? verId;
        try {
          final decoded = jsonDecode(response.body);
          if (decoded is Map<String, dynamic> &&
              decoded['verificationId'] is String &&
              (decoded['verificationId'] as String).isNotEmpty) {
            verId = decoded['verificationId'] as String;
          }
        } catch (_) {}

        if (verId == null) {
          throw AuthException('Unable to send Email OTP. Please try again.');
        }

        _lastSentAtByEmail[clean] = DateTime.now();
        _remoteVerificationEmails[verId] = clean;
        onCodeSent?.call(verId);
        return verId;
      } catch (e) {
        if (e is ValidationException) {
          onError?.call(e.message);
          rethrow;
        }
        if (e is AuthException) {
          onError?.call(e.message);
          rethrow;
        }
        debugPrint('[Email OTP] Gateway dispatch error: $e');
        const msg = 'Unable to send Email OTP. Please try again.';
        onError?.call(msg);
        throw AuthException(msg);
      }
    }

    // 3. Automated Test Environment only (when no HTTP client/backend is attached)
    if (isInTestEnvironment) {
      final dynamicOtp = (100000 + Random.secure().nextInt(900000)).toString();
      final verificationId =
          'scz_email_ver_${DateTime.now().millisecondsSinceEpoch}_${IdGenerator.generateId()}';
      _storeTestSession(
        verificationId: verificationId,
        email: clean,
        otp: dynamicOtp,
        previousSession: _findLatestTestSessionForEmail(clean),
      );
      _lastSentAtByEmail[clean] = DateTime.now();
      debugPrint(
          '[Email OTP] Test environment active: simulated Email OTP dispatch confirmed for ${maskEmail(clean)}.');
      onCodeSent?.call(verificationId);
      return verificationId;
    }

    // 4. Non-web build without configured Email OTP endpoint -> strict failure
    debugPrint(
        '[Email OTP] CRITICAL: EMAIL_OTP_GATEWAY_URL / EMAIL_OTP_VERIFY_URL is not configured.');
    const msg =
        'Unable to send Email OTP. Email verification service is not configured. Please check deployment settings.';
    onError?.call(msg);
    throw AuthException(msg);
  }

  /// Verifies the entered 6-digit Email OTP code via `/api/verify-email-otp`.
  Future<bool> verifyEmailOtp({
    required String email,
    required String otp,
    String? verificationId,
  }) async {
    final cleanOtp = otp.trim();
    if (cleanOtp.length != 6 || int.tryParse(cleanOtp) == null) {
      throw ValidationException('Please enter the complete 6-digit OTP.');
    }

    final cleanEmail = normalizeEmail(email);
    if (!isValidEmail(cleanEmail)) {
      throw ValidationException('Please enter a valid email address.');
    }

    // 1. Server-side verification via `/api/verify-email-otp`
    if (isEmailOtpConfigured) {
      if (verificationId == null || verificationId.trim().isEmpty) {
        throw AuthException('OTP expired. Please request a new OTP.');
      }
      try {
        final response = await _http
            .post(
              Uri.parse(verifyEndpointUrl),
              headers: const {'Content-Type': 'application/json'},
              body: jsonEncode({
                'email': cleanEmail,
                'otp': cleanOtp,
                'verificationId': verificationId.trim(),
              }),
            )
            .timeout(const Duration(seconds: 15));

        if (response.statusCode == 200) {
          final decoded = jsonDecode(response.body);
          if (decoded is Map<String, dynamic> && decoded['verified'] == true) {
            _remoteVerificationEmails.remove(verificationId);
            _lastSentAtByEmail.remove(cleanEmail);
            return true;
          }
          throw AuthException(
              'Invalid OTP. Please check the code and try again.');
        }

        final serverError = _extractServerError(response.body);
        if (response.statusCode == 429) {
          throw AuthException(
            serverError ?? 'Too many attempts. Please wait and try again.',
          );
        }
        if (response.statusCode == 410) {
          throw AuthException(
            serverError ?? 'OTP expired. Please request a new OTP.',
          );
        }
        if (response.statusCode == 400) {
          throw AuthException(
            serverError ?? 'Please enter the complete 6-digit OTP.',
          );
        }
        throw AuthException(
          serverError ?? 'Invalid OTP. Please check the code and try again.',
        );
      } catch (e) {
        if (e is AuthException || e is ValidationException) rethrow;
        throw AuthException('Unable to verify Email OTP. Please try again.');
      }
    }

    // 2. Automated Test Environment only
    if (isInTestEnvironment) {
      EmailOtpSession? session;
      if (verificationId != null && _testSessions.containsKey(verificationId)) {
        session = _testSessions[verificationId];
      } else {
        session = _findLatestTestSessionForEmail(cleanEmail);
      }

      if (session == null || session.isUsed || session.email != cleanEmail) {
        throw AuthException('OTP expired. Please request a new OTP.');
      }

      if (DateTime.now().isAfter(session.expiresAt)) {
        _testSessions.remove(session.verificationId);
        throw AuthException('OTP expired. Please request a new OTP.');
      }

      if (session.attempts >= 5) {
        _testSessions.remove(session.verificationId);
        throw AuthException('Too many attempts. Please wait and try again.');
      }

      if (session.otp != cleanOtp) {
        session.attempts++;
        throw AuthException(
            'Invalid OTP. Please check the code and try again.');
      }

      session.isUsed = true;
      _testSessions.remove(session.verificationId);
      _lastSentAtByEmail.remove(cleanEmail);
      return true;
    }

    throw AuthException(
      'Unable to verify Email OTP. Email verification service is not configured.',
    );
  }

  String? _extractServerError(String responseBody) {
    try {
      final decoded = jsonDecode(responseBody);
      if (decoded is Map<String, dynamic> && decoded['error'] is String) {
        final msg = (decoded['error'] as String).trim();
        if (msg.isNotEmpty) return msg;
      }
    } catch (_) {}
    return null;
  }

  void _storeTestSession({
    required String verificationId,
    required String email,
    required String otp,
    EmailOtpSession? previousSession,
  }) {
    final now = DateTime.now();
    _testSessions[verificationId] = EmailOtpSession(
      verificationId: verificationId,
      email: email,
      otp: otp,
      createdAt: now,
      expiresAt: now.add(const Duration(minutes: 5)),
      lastSentAt: now,
    );
    if (previousSession != null &&
        previousSession.verificationId != verificationId) {
      previousSession.isUsed = true;
    }
  }

  EmailOtpSession? _findLatestTestSessionForEmail(String cleanEmail) {
    EmailOtpSession? latest;
    for (final s in _testSessions.values) {
      if (s.email == cleanEmail && !s.isUsed) {
        if (latest == null || s.createdAt.isAfter(latest.createdAt)) {
          latest = s;
        }
      }
    }
    return latest;
  }

  // --- Methods for Automated Testing Only ---

  @visibleForTesting
  String? getGeneratedOtpForTesting(String verificationId) {
    return _testSessions[verificationId]?.otp;
  }

  @visibleForTesting
  String? getLatestOtpForEmailForTesting(String email) {
    return _findLatestTestSessionForEmail(normalizeEmail(email))?.otp;
  }

  @visibleForTesting
  void expireSessionForTesting(String verificationId) {
    final s = _testSessions[verificationId];
    if (s != null) {
      s.expiresAt = DateTime.now().subtract(const Duration(seconds: 10));
    }
  }

  @visibleForTesting
  void clearSessionsForTesting() {
    _testSessions.clear();
    _lastSentAtByEmail.clear();
    _remoteVerificationEmails.clear();
    _httpClient = null;
  }
}
