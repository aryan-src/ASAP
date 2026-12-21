import 'package:asap_core/asap_core.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

class LoginScreen extends StatefulWidget {
  final String initialBaseUrl;
  final int pendingQueueCount;
  final bool sessionExpiredNotice;
  final http.Client? httpClient;
  final Future<void> Function(AuthSession session, String baseUrl) onLoginSuccess;
  final VoidCallback onEmergencyTriggerRequested;

  const LoginScreen({
    super.key,
    required this.initialBaseUrl,
    required this.onLoginSuccess,
    required this.onEmergencyTriggerRequested,
    this.pendingQueueCount = 0,
    this.sessionExpiredNotice = false,
    this.httpClient,
  });

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _formKey = GlobalKey<FormState>();
  final _userIdController = TextEditingController();
  final _passwordController = TextEditingController();
  late final TextEditingController _baseUrlController;

  bool _isSubmitting = false;
  bool _obscurePassword = true;
  bool _showServerField = false;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    _baseUrlController = TextEditingController(text: widget.initialBaseUrl);
  }

  @override
  void dispose() {
    _userIdController.dispose();
    _passwordController.dispose();
    _baseUrlController.dispose();
    super.dispose();
  }

  Future<void> _submitLogin() async {
    if (_isSubmitting) return;
    if (!(_formKey.currentState?.validate() ?? false)) return;

    final userId = _userIdController.text.trim();
    final password = _passwordController.text;
    final baseUrl = ApiService.normalizeBaseUrl(_baseUrlController.text);

    if (baseUrl.isEmpty) {
      setState(() {
        _showServerField = true;
        _errorMessage = 'Enter a valid backend server URL.';
      });
      return;
    }

    setState(() {
      _isSubmitting = true;
      _errorMessage = null;
    });

    try {
      final session = await ApiService.login(
        rawBaseUrl: baseUrl,
        userId: userId,
        password: password,
        client: widget.httpClient,
      );

      if (session.role != 'student') {
        if (!mounted) return;
        setState(() {
          _isSubmitting = false;
          _errorMessage =
              'This app is for students only. Use ASAP Guard for ${session.role} accounts.';
        });
        return;
      }

      await widget.onLoginSuccess(session, baseUrl);
    } on ApiHttpException catch (e) {
      if (!mounted) return;
      setState(() {
        _isSubmitting = false;
        _errorMessage = e.message;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _isSubmitting = false;
        _errorMessage =
            'Unable to reach ASAP server. Check your connection or trigger Offline SOS below.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: const Color(0xFF161B22),
        title: const Row(
          children: [
            Icon(Icons.shield_outlined, color: Color(0xFFFF3B30)),
            SizedBox(width: 8),
            Text(
              'ASAP STUDENT LOGIN',
              style: TextStyle(
                fontWeight: FontWeight.bold,
                letterSpacing: 1.1,
                fontSize: 16,
              ),
            ),
          ],
        ),
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Form(
            key: _formKey,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (widget.sessionExpiredNotice) ...[
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: const Color(0xFF3A240C),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: Colors.amberAccent.withValues(alpha: 0.6),
                      ),
                    ),
                    child: const Row(
                      children: [
                        Icon(Icons.info_outline, color: Colors.amberAccent),
                        SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            'Your session expired. Sign in again to sync queued alerts and campus Safe Havens.',
                            style: TextStyle(
                              color: Colors.amberAccent,
                              fontSize: 12,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                if (widget.pendingQueueCount > 0) ...[
                  Container(
                    key: const ValueKey('login_pending_queue_banner'),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: const Color(0xFF1C2733),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: const Color(0xFF58A6FF).withValues(alpha: 0.5),
                      ),
                    ),
                    child: Row(
                      children: [
                        const Icon(Icons.cloud_upload_outlined,
                            color: Color(0xFF58A6FF)),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            '${widget.pendingQueueCount} queued offline alert item(s) preserved on this device. Sign in to sync.',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                Card(
                  color: const Color(0xFF161B22),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                    side: BorderSide(
                      color: Colors.white.withValues(alpha: 0.1),
                    ),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const Text(
                          'Sign in with your campus student ID',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(height: 14),
                        TextFormField(
                          key: const ValueKey('login_user_id_field'),
                          controller: _userIdController,
                          textInputAction: TextInputAction.next,
                          autocorrect: false,
                          enableSuggestions: false,
                          decoration: const InputDecoration(
                            labelText: 'Campus Registration ID',
                            hintText: 'e.g. STU_101',
                            prefixIcon: Icon(Icons.badge_outlined),
                            border: OutlineInputBorder(),
                          ),
                          validator: (v) {
                            if (v == null || v.trim().isEmpty) {
                              return 'Enter your student ID';
                            }
                            return null;
                          },
                        ),
                        const SizedBox(height: 12),
                        TextFormField(
                          key: const ValueKey('login_password_field'),
                          controller: _passwordController,
                          obscureText: _obscurePassword,
                          textInputAction: TextInputAction.done,
                          onFieldSubmitted: (_) => _submitLogin(),
                          decoration: InputDecoration(
                            labelText: 'Password',
                            prefixIcon: const Icon(Icons.lock_outline),
                            border: const OutlineInputBorder(),
                            suffixIcon: IconButton(
                              onPressed: () {
                                setState(() {
                                  _obscurePassword = !_obscurePassword;
                                });
                              },
                              icon: Icon(
                                _obscurePassword
                                    ? Icons.visibility_outlined
                                    : Icons.visibility_off_outlined,
                              ),
                            ),
                          ),
                          validator: (v) {
                            if (v == null || v.isEmpty) {
                              return 'Enter your password';
                            }
                            return null;
                          },
                        ),
                        const SizedBox(height: 8),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton.icon(
                            key: const ValueKey('login_server_url_toggle'),
                            onPressed: () {
                              setState(() {
                                _showServerField = !_showServerField;
                              });
                            },
                            icon: const Icon(Icons.dns_outlined, size: 16),
                            label: Text(
                              _showServerField
                                  ? 'Hide Server URL'
                                  : 'Server URL (${_baseUrlController.text})',
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                        ),
                        if (_showServerField) ...[
                          TextFormField(
                            key: const ValueKey('login_server_url_field'),
                            controller: _baseUrlController,
                            keyboardType: TextInputType.url,
                            autocorrect: false,
                            decoration: const InputDecoration(
                              labelText: 'Backend Base URL',
                              hintText: 'http://192.168.1.10:8000',
                              prefixIcon: Icon(Icons.link),
                              border: OutlineInputBorder(),
                            ),
                          ),
                          const SizedBox(height: 12),
                        ],
                        if (_errorMessage != null) ...[
                          const SizedBox(height: 4),
                          Container(
                            key: const ValueKey('login_error_banner'),
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: Colors.redAccent.withValues(alpha: 0.15),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: Colors.redAccent.withValues(alpha: 0.5),
                              ),
                            ),
                            child: Text(
                              _errorMessage!,
                              style: const TextStyle(
                                color: Colors.redAccent,
                                fontSize: 12,
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(height: 14),
                        FilledButton(
                          key: const ValueKey('login_submit_button'),
                          onPressed: _isSubmitting ? null : _submitLogin,
                          style: FilledButton.styleFrom(
                            backgroundColor: const Color(0xFF238636),
                            padding: const EdgeInsets.symmetric(vertical: 14),
                          ),
                          child: _isSubmitting
                              ? const SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: Colors.white,
                                  ),
                                )
                              : const Text(
                                  'SIGN IN',
                                  style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    letterSpacing: 1.0,
                                  ),
                                ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: const Color(0xFF2B1014),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: const Color(0xFFFF3B30).withValues(alpha: 0.6),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const Text(
                        'IN AN EMERGENCY RIGHT NOW?',
                        style: TextStyle(
                          color: Color(0xFFFF6961),
                          fontWeight: FontWeight.bold,
                          fontSize: 12,
                          letterSpacing: 1.0,
                        ),
                      ),
                      const SizedBox(height: 6),
                      const Text(
                        'You do not need an active login to send an SOS. It will open SMS fallback and queue locally until sign-in.',
                        style: TextStyle(color: Colors.white70, fontSize: 12),
                      ),
                      const SizedBox(height: 12),
                      FilledButton.icon(
                        key: const ValueKey('login_emergency_sos_button'),
                        onPressed: widget.onEmergencyTriggerRequested,
                        style: FilledButton.styleFrom(
                          backgroundColor: const Color(0xFFFF3B30),
                          padding: const EdgeInsets.symmetric(vertical: 14),
                        ),
                        icon: const Icon(Icons.warning_amber_rounded),
                        label: const Text(
                          'TRIGGER EMERGENCY SOS',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            letterSpacing: 0.8,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
