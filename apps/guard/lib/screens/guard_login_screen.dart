import 'package:asap_core/asap_core.dart';
import 'package:material_ui/material_ui.dart';

import '../services/guard_app_controller.dart';

class GuardLoginScreen extends StatefulWidget {
  final GuardAppController controller;

  const GuardLoginScreen({super.key, required this.controller});

  @override
  State<GuardLoginScreen> createState() => _GuardLoginScreenState();
}

class _GuardLoginScreenState extends State<GuardLoginScreen> {
  final _formKey = GlobalKey<FormState>();
  final _userIdController = TextEditingController();
  final _passwordController = TextEditingController();
  late final TextEditingController _baseUrlController;

  bool _obscurePassword = true;
  bool _showServerField = false;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    _baseUrlController =
        TextEditingController(text: widget.controller.session.baseUrl);
  }

  @override
  void dispose() {
    _userIdController.dispose();
    _passwordController.dispose();
    _baseUrlController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (!(_formKey.currentState?.validate() ?? false)) return;
    setState(() {
      _errorMessage = null;
    });
    widget.controller.clearSessionNotice();

    try {
      await widget.controller.login(
        userId: _userIdController.text.trim(),
        password: _passwordController.text,
        baseUrl: _baseUrlController.text.trim(),
      );
    } on ApiHttpException catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMessage = e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMessage = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final notice = widget.controller.sessionNotice;
    final busy = widget.controller.isBusy;

    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Card(
                color: const Color(0xFF0F172A),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                  side: const BorderSide(color: Color(0xFF1E293B)),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Form(
                    key: _formKey,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: const Color(0xFF991B1B)
                                    .withValues(alpha: 0.22),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: const Icon(
                                Icons.shield,
                                color: Color(0xFFF87171),
                                size: 28,
                              ),
                            ),
                            const SizedBox(width: 12),
                            const Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'ASAP Guard',
                                    style: TextStyle(
                                      fontSize: 22,
                                      fontWeight: FontWeight.bold,
                                      color: Colors.white,
                                    ),
                                  ),
                                  Text(
                                    'Campus Patrol Dispatch',
                                    style: TextStyle(
                                      fontSize: 13,
                                      color: Color(0xFF94A3B8),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 20),
                        if (widget.controller.pendingAcknowledgeIncidentId != null) ...[
                          Container(
                            key: const ValueKey('guard_login_pending_ack_banner'),
                            padding: const EdgeInsets.all(12),
                            margin: const EdgeInsets.only(bottom: 16),
                            decoration: BoxDecoration(
                              color: const Color(0xFF7F1D1D),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: const Color(0xFFF87171)),
                            ),
                            child: const Text(
                              'ACTIVE SOS ALARM RINGING — Sign in to complete acknowledging this incident.',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 13,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ],
                        if (notice != null && notice.isNotEmpty) ...[
                          _StatusNoticeBox(
                            message: notice,
                            isError: notice.contains('expired'),
                          ),
                          const SizedBox(height: 16),
                        ],
                        if (_errorMessage != null) ...[
                          _StatusNoticeBox(
                            message: _errorMessage!,
                            isError: true,
                          ),
                          const SizedBox(height: 16),
                        ],
                        TextFormField(
                          key: const ValueKey('guard_login_user_id'),
                          controller: _userIdController,
                          enabled: !busy,
                          textInputAction: TextInputAction.next,
                          autocorrect: false,
                          decoration: const InputDecoration(
                            labelText: 'Guard ID',
                            hintText: 'e.g. GRD_01',
                            prefixIcon: Icon(Icons.badge_outlined),
                            border: OutlineInputBorder(),
                          ),
                          validator: (value) {
                            if (value == null || value.trim().isEmpty) {
                              return 'Enter your Guard ID';
                            }
                            return null;
                          },
                        ),
                        const SizedBox(height: 14),
                        TextFormField(
                          key: const ValueKey('guard_login_password'),
                          controller: _passwordController,
                          enabled: !busy,
                          obscureText: _obscurePassword,
                          textInputAction: TextInputAction.done,
                          onFieldSubmitted: (_) => _submit(),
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
                          validator: (value) {
                            if (value == null || value.isEmpty) {
                              return 'Enter your password';
                            }
                            return null;
                          },
                        ),
                        const SizedBox(height: 8),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton.icon(
                            onPressed: busy
                                ? null
                                : () {
                                    setState(() {
                                      _showServerField = !_showServerField;
                                    });
                                  },
                            icon: const Icon(Icons.dns_outlined, size: 16),
                            label: Text(
                              _showServerField
                                  ? 'Hide server URL'
                                  : 'Server URL settings',
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                        ),
                        if (_showServerField) ...[
                          TextFormField(
                            key: const ValueKey('guard_login_base_url'),
                            controller: _baseUrlController,
                            enabled: !busy,
                            keyboardType: TextInputType.url,
                            autocorrect: false,
                            decoration: const InputDecoration(
                              labelText: 'Backend URL',
                              hintText: 'https://...',
                              prefixIcon: Icon(Icons.link),
                              border: OutlineInputBorder(),
                            ),
                            validator: (value) {
                              if (value == null ||
                                  ApiService.normalizeBaseUrl(value).isEmpty) {
                                return 'Enter a backend URL';
                              }
                              return null;
                            },
                          ),
                          const SizedBox(height: 12),
                        ],
                        const SizedBox(height: 12),
                        FilledButton.icon(
                          key: const ValueKey('guard_login_submit'),
                          onPressed: busy ? null : _submit,
                          style: FilledButton.styleFrom(
                            backgroundColor: const Color(0xFFDC2626),
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(vertical: 14),
                          ),
                          icon: busy
                              ? const SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: Colors.white,
                                  ),
                                )
                              : const Icon(Icons.login),
                          label: Text(busy ? 'Signing in...' : 'Sign In'),
                        ),
                        const SizedBox(height: 10),
                        const Text(
                          'Guard accounts only. Sessions expire after 12 hours.',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 12,
                            color: Color(0xFF94A3B8),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _StatusNoticeBox extends StatelessWidget {
  final String message;
  final bool isError;

  const _StatusNoticeBox({
    required this.message,
    required this.isError,
  });

  @override
  Widget build(BuildContext context) {
    final borderColor =
        isError ? const Color(0xFFEF4444) : const Color(0xFFF59E0B);
    final bgColor = borderColor.withValues(alpha: 0.14);
    final textColor =
        isError ? const Color(0xFFFCA5A5) : const Color(0xFFFDE68A);

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: borderColor.withValues(alpha: 0.6)),
      ),
      child: Text(
        message,
        style: TextStyle(color: textColor, fontSize: 13),
      ),
    );
  }
}
