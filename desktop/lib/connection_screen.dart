import 'package:flutter/material.dart';

import 'connection_api.dart';

const zoomDarkBlue = Color(0xFF065274);
const zoomLightBlue = Color(0xFF019CDF);

class ConnectionScreen extends StatefulWidget {
  const ConnectionScreen({required this.api, super.key});

  final ConnectionApi api;

  @override
  State<ConnectionScreen> createState() => _ConnectionScreenState();
}

class _ConnectionScreenState extends State<ConnectionScreen> {
  bool _checking = false;
  EndpointStatus _backend = const EndpointStatus(
    kind: EndpointKind.unavailable,
    message: 'Not checked',
  );
  EndpointStatus _database = const EndpointStatus(
    kind: EndpointKind.unavailable,
    message: 'Not checked',
  );
  DateTime? _checkedAt;

  Future<void> _check() async {
    if (_checking) {
      return;
    }
    setState(() {
      _checking = true;
      _backend = const EndpointStatus(
        kind: EndpointKind.unavailable,
        message: 'Checking...',
      );
      _database = const EndpointStatus(
        kind: EndpointKind.unavailable,
        message: 'Checking...',
      );
    });

    final report = await widget.api.check();
    if (!mounted) {
      return;
    }
    setState(() {
      _checking = false;
      _backend = report.backend;
      _database = report.database;
      _checkedAt = DateTime.now();
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 40),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (Navigator.canPop(context))
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton(
                        onPressed: () => Navigator.of(context).pop(),
                        child: const Text('Back'),
                      ),
                    ),
                  const _Heading(),
                  const SizedBox(height: 32),
                  _StatusCard(label: 'Backend', status: _backend),
                  const SizedBox(height: 16),
                  _StatusCard(label: 'Database', status: _database),
                  const SizedBox(height: 32),
                  FilledButton(
                    key: const Key('check-connection'),
                    onPressed: _checking ? null : _check,
                    style: FilledButton.styleFrom(
                      backgroundColor: zoomLightBlue,
                      disabledBackgroundColor: zoomLightBlue.withValues(
                        alpha: 0.45,
                      ),
                      foregroundColor: Colors.white,
                      disabledForegroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 18),
                      textStyle: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    child: Text(_checking ? 'Checking...' : 'Check connection'),
                  ),
                  const SizedBox(height: 20),
                  Text(
                    _checkedAt == null
                        ? 'Last check: Not yet'
                        : 'Last check: ${_formatTime(_checkedAt!)}',
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: zoomDarkBlue, fontSize: 15),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Heading extends StatelessWidget {
  const _Heading();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 36),
      decoration: BoxDecoration(
        color: zoomDarkBlue,
        borderRadius: BorderRadius.circular(20),
      ),
      child: const Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Zoom Accounting',
            style: TextStyle(
              color: Colors.white,
              fontSize: 34,
              fontWeight: FontWeight.w700,
              height: 1.2,
            ),
          ),
          SizedBox(height: 12),
          Text(
            'Local service connection',
            style: TextStyle(color: Colors.white, fontSize: 16, height: 1.4),
          ),
        ],
      ),
    );
  }
}

class _StatusCard extends StatelessWidget {
  const _StatusCard({required this.label, required this.status});

  final String label;
  final EndpointStatus status;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: _accent(status).withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: const TextStyle(
              color: zoomDarkBlue,
              fontSize: 14,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.4,
            ),
          ),
          const SizedBox(height: 10),
          Text(
            status.message,
            style: TextStyle(
              color: _accent(status),
              fontSize: 22,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  Color _accent(EndpointStatus status) {
    return switch (status.kind) {
      EndpointKind.connected => zoomLightBlue,
      EndpointKind.timedOut || EndpointKind.invalid => const Color(0xFF9B3A3A),
      EndpointKind.unavailable =>
        status.message == 'Not checked' || status.message == 'Checking...'
            ? zoomDarkBlue
            : const Color(0xFF9B3A3A),
    };
  }
}

String _formatTime(DateTime value) {
  final local = value.toLocal();
  String two(int number) => number.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
}
