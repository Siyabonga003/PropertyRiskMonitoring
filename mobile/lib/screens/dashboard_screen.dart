import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:google_fonts/google_fonts.dart';

import '../services/api_service.dart';
import '../services/realtime_service.dart';
import '../services/fcm_registration_service.dart';
import '../theme/app_theme.dart';

/// REDESIGN NOTES
/// Card size follows function (urgency x how often it is used):
/// - Status and the active incident are ONE card: compact when safe, expanded
///   with the Acknowledge action when a hazard is active.
/// - Security mode is a compact control, sensors are one list card, and rare
///   actions (pair device, add property) are small buttons.
/// - One flat background (AppColors.background), structure from 1px borders.
///   Set AppColors.background to Colors.black (or white); other colours unchanged.
/// - All logic in _DashboardScreenState is unchanged.

class DashboardScreen extends StatefulWidget {
  final ApiService apiService;
  final RealtimeService realtimeService;
  const DashboardScreen({super.key, required this.apiService, required this.realtimeService});
  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen> {
  Map<String, dynamic>? _user;
  MonitoringSnapshot? _snapshot;
  StreamSubscription<MonitoringSnapshot>? _subscription;
  StreamSubscription<String>? _errorSubscription;
  late final FcmRegistrationService _fcm;
  bool _loading = true;
  String? _error;
  int _tab = 0;
  String? _propertyId;
  bool _notifications = false;

  bool get _owner => _role == 'PROPERTY_OWNER';
  String get _role => (_user?['role'] ?? '').toString().toUpperCase();
  Map<String, dynamic>? get _property {
    final rows = _snapshot?.properties ?? const <Map<String, dynamic>>[];
    for (final row in rows) {
      if (row['id']?.toString() == _propertyId) return row;
    }
    return rows.isEmpty ? null : rows.first;
  }

  @override
  void initState() {
    super.initState();
    _fcm = FcmRegistrationService(widget.apiService);
    _subscription = widget.realtimeService.snapshots.listen((value) {
      if (!mounted) return;
      setState(() {
        _snapshot = value;
        _error = null;
        _propertyId ??= value.properties.isNotEmpty ? value.properties.first['id']?.toString() : null;
      });
    });
    _errorSubscription = widget.realtimeService.errors.listen((message) {
      if (!mounted) return;
      if (message.toLowerCase().contains('session has expired')) { _signOut(); return; }
      setState(() => _error = message);
    });
    _restoreSession();
  }

  Future<void> _restoreSession() async {
    try {
      _notifications = await widget.apiService.notificationPreference();
      final token = await widget.apiService.token;
      if (token != null) {
        _user = await widget.apiService.me();
        await widget.realtimeService.start();
        final fcmReady = await _fcm.activate();
        _notifications = fcmReady;
        await widget.apiService.updateNotificationPreference(fcmReady);
      }
    } on ApiException catch (e) {
      _error = e.message;
    } catch (_) {
      _error = 'Incorrect email or password';
    }
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _signedIn(Map<String, dynamic> user) async {
    setState(() { _user = user; _error = null; _loading = true; });
    try {
      await widget.realtimeService.start();
      final fcmReady = await _fcm.activate();
      _notifications = fcmReady;
      await widget.apiService.updateNotificationPreference(fcmReady);
      if (mounted) setState(() => _loading = false);
    } on ApiException catch (e) {
      if (mounted) setState(() { _loading = false; _error = e.message; });
    }
  }

  Future<void> _signOut() async {
    await _fcm.deactivate();
    await widget.apiService.clearSession();
    widget.realtimeService.stop();
    if (mounted) setState(() { _user = null; _snapshot = null; _tab = 0; });
  }

  Future<void> _setArming(String armingState) async {
    final id = _propertyId ?? _property?['id']?.toString();
    if (id == null) { _toast('Select a property first.'); return; }
    try {
      await widget.apiService.updateArmingState(id, armingState);
      await widget.realtimeService.refresh();
      _toast(_armingLabel(armingState) == null ? 'Security mode updated.' : 'Security mode: ${_armingLabel(armingState)}');
    } on ApiException catch (e) { _toast(e.message); }
  }

  Future<void> _acknowledge(Map<String, dynamic> item) async {
    try {
      final updated = await widget.apiService.acknowledge(item['id'].toString());
      setState(() {
        final incidents = List<Map<String, dynamic>>.from(_snapshot?.incidents ?? const []);
        final i = incidents.indexWhere((x) => x['id'] == item['id']);
        if (i >= 0) incidents[i] = updated;
        final old = _snapshot;
        if (old != null) _snapshot = MonitoringSnapshot(properties: old.properties, devices: old.devices, incidents: incidents, zonesByProperty: old.zonesByProperty, readings: old.readings, updatedAt: DateTime.now());
      });
      await widget.realtimeService.refresh();
    } on ApiException catch (e) { _toast(e.message); }
  }

  Future<void> _setNotifications(bool enabled) async {
    if (enabled) {
      final registered = await _fcm.activate();
      if (!registered) {
        if (mounted) _toast('Set up Firebase for this app and allow notifications to enable push alerts.');
        return;
      }
    } else {
      await _fcm.deactivate();
    }
    await widget.apiService.updateNotificationPreference(enabled);
    if (mounted) setState(() => _notifications = enabled);
  }

  void _toast(String message) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message), backgroundColor: AppColors.surfaceRaised));

  @override
  void dispose() { _subscription?.cancel(); _errorSubscription?.cancel(); super.dispose(); }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const _LoadingScreen();
    if (_user == null) return _AuthScreen(api: widget.apiService, error: _error, onSuccess: _signedIn);
    if (_snapshot == null && _error != null) {
      return _Shell(tab: _tab, onTab: (v) => setState(() => _tab = v),
          child: _ErrorState(message: _error!, retry: () => widget.realtimeService.start()));
    }
    final activeIncidents = (_snapshot?.incidents ?? const <Map<String, dynamic>>[]).where((x) => x['status']?.toString() == 'ACTIVE').toList();
    final pages = [
      _HomePage(snapshot: _snapshot, error: _error, property: _property, owner: _owner, onSelectProperty: (id) => setState(() => _propertyId = id), onViewSensors: () => _push(_SensorsPage(snapshot: _snapshot, property: _property)), onOpenPair: _owner ? () => _push(_PairPage(api: widget.apiService, properties: _snapshot?.properties ?? const [])) : null, onOpenAlerts: () => setState(() => _tab = 1), onAck: _acknowledge, onRefresh: widget.realtimeService.refresh, onSetArming: _setArming),
      _AlertsPage(incidents: _snapshot?.incidents ?? const [], properties: _snapshot?.properties ?? const [], onAck: _acknowledge),
      _SettingsPage(user: _user!, owner: _owner, onSignOut: _signOut, onManageAccess: () => _push(_AccessPage(api: widget.apiService, property: _property, owner: _owner)), onAddProperty: _owner ? () => _addProperty() : null, notifications: _notifications, onNotifications: _setNotifications),
    ];
    return _Shell(tab: _tab, onTab: (v) => setState(() => _tab = v), alertCount: activeIncidents.length, alertColor: activeIncidents.any((x) => x['severity'] == 'CRITICAL') ? AppColors.danger : AppColors.warning, child: pages[_tab]);
  }

  void _push(Widget page) => Navigator.of(context).push(MaterialPageRoute(builder: (_) => page));

  Future<void> _addProperty() async {
    final name = TextEditingController();
    final address = TextEditingController();
    final result = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      backgroundColor: AppColors.background,
      shape: _dialogShape,
      title: const Text('Add property'),
      content: Column(mainAxisSize: MainAxisSize.min, children: [TextField(controller: name, decoration: const InputDecoration(labelText: 'Property name')), const SizedBox(height: 12), TextField(controller: address, decoration: const InputDecoration(labelText: 'Address'))]),
      actions: [TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')), TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Create'))],
    ));
    if (result != true || name.text.trim().isEmpty) return;
    try { await widget.apiService.createProperty(name: name.text.trim(), address: address.text.trim()); await widget.realtimeService.refresh(); }
    on ApiException catch (e) { _toast(e.message); }
  }
}

// ───────────────────────── Shared building blocks ─────────────────────────

final _dialogShape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(18), side: const BorderSide(color: AppColors.border));

/// Flat, borderless-fill container. The only visual structure is the outline.
class _Card extends StatelessWidget {
  final Widget child; final Color? borderColor; final double borderWidth; final EdgeInsetsGeometry padding;
  const _Card({required this.child, this.borderColor, this.borderWidth = 1, this.padding = const EdgeInsets.all(16)});
  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    padding: padding,
    decoration: BoxDecoration(color: AppColors.background, borderRadius: BorderRadius.circular(14), border: Border.all(color: borderColor ?? AppColors.border, width: borderWidth)),
    child: child,
  );
}

class _SectionTitle extends StatelessWidget {
  final String text; final Widget? trailing;
  const _SectionTitle(this.text, {this.trailing});
  @override
  Widget build(BuildContext context) => Row(children: [
    Expanded(child: Text(text, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: AppColors.textPrimary))),
    if (trailing != null) trailing!,
  ]);
}

class _PageTitle extends StatelessWidget {
  final String title; final String? subtitle;
  const _PageTitle(this.title, [this.subtitle]);
  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    Text(title, style: GoogleFonts.inter(fontSize: 30, fontWeight: FontWeight.w700, letterSpacing: -.8, color: AppColors.textPrimary)),
    if (subtitle != null) ...[const SizedBox(height: 6), Text(subtitle!, style: const TextStyle(color: AppColors.textSecondary, fontSize: 14))],
  ]);
}

class _StatusDot extends StatelessWidget {
  final Color color; final double size;
  const _StatusDot({required this.color, this.size = 9});
  @override
  Widget build(BuildContext context) => Container(width: size, height: size, decoration: BoxDecoration(color: color, shape: BoxShape.circle));
}

/// Small outlined tag, used for severity / online state.
class _Tag extends StatelessWidget {
  final String text; final Color color;
  const _Tag(this.text, this.color);
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
    decoration: BoxDecoration(borderRadius: BorderRadius.circular(20), border: Border.all(color: color.withValues(alpha: .6))),
    child: Text(text, style: TextStyle(color: color, fontSize: 11, fontWeight: FontWeight.w600)),
  );
}

class _LoadingScreen extends StatelessWidget {
  const _LoadingScreen();
  @override
  Widget build(BuildContext context) => const Scaffold(backgroundColor: AppColors.background, body: Center(child: CircularProgressIndicator(color: AppColors.primary)));
}

class _Shell extends StatelessWidget {
  final int tab; final ValueChanged<int> onTab; final Widget child; final int alertCount; final Color alertColor;
  const _Shell({required this.tab, required this.onTab, required this.child, this.alertCount = 0, this.alertColor = AppColors.danger});
  static const _items = [(Icons.shield_outlined, Icons.shield, 'Home'), (Icons.notifications_none, Icons.notifications, 'Alerts'), (Icons.tune, Icons.tune, 'Settings')];
  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: AppColors.background,
    body: SafeArea(child: child),
    bottomNavigationBar: Container(
      decoration: const BoxDecoration(color: AppColors.background, border: Border(top: BorderSide(color: AppColors.border))),
      padding: EdgeInsets.only(bottom: MediaQuery.paddingOf(context).bottom),
      child: Row(children: List.generate(3, (i) {
        final active = tab == i;
        final color = active ? AppColors.primary : AppColors.muted;
        final icon = Icon(active ? _items[i].$2 : _items[i].$1, color: color, size: 22);
        return Expanded(child: InkWell(
          onTap: () => onTab(i),
          child: SizedBox(height: 56, child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
            // The badge keeps unacknowledged incidents visible from every tab.
            i == 1 && alertCount > 0 ? Badge(label: Text('$alertCount'), backgroundColor: alertColor, textColor: AppColors.background, child: icon) : icon,
            const SizedBox(height: 3),
            Text(_items[i].$3, style: TextStyle(color: color, fontSize: 11, fontWeight: active ? FontWeight.w600 : FontWeight.w400)),
          ])),
        ));
      })),
    ),
  );
}

// ───────────────────────────── Auth ─────────────────────────────

class _AuthScreen extends StatefulWidget {
  final ApiService api; final String? error; final ValueChanged<Map<String, dynamic>> onSuccess;
  const _AuthScreen({required this.api, required this.error, required this.onSuccess});
  @override State<_AuthScreen> createState() => _AuthScreenState();
}
class _AuthScreenState extends State<_AuthScreen> {
  final _form = GlobalKey<FormState>(); final _name = TextEditingController(); final _email = TextEditingController(); final _password = TextEditingController();
  bool _register = false, _busy = false; String? _error;
  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: AppColors.background,
    body: SafeArea(child: Center(child: SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 32),
      child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 440), child: Form(key: _form, child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          const Icon(Icons.shield_outlined, color: AppColors.primary, size: 26),
          const SizedBox(width: 10),
          RichText(text: TextSpan(style: GoogleFonts.inter(fontSize: 24, fontWeight: FontWeight.w700, letterSpacing: -.6), children: const [TextSpan(text: 'Property', style: TextStyle(color: AppColors.textPrimary)), TextSpan(text: 'Guard', style: TextStyle(color: AppColors.primary))])),
        ]),
        const SizedBox(height: 56),
        Text(_register ? 'Create your account' : 'Welcome back', style: GoogleFonts.inter(fontSize: 32, fontWeight: FontWeight.w700, letterSpacing: -.9, color: AppColors.textPrimary)),
        const SizedBox(height: 10),
        const Text('Monitor. Detect. Stay safe.', style: TextStyle(color: AppColors.textSecondary, fontSize: 15)),
        const SizedBox(height: 32),
        if (_register) ...[TextFormField(controller: _name, textCapitalization: TextCapitalization.words, decoration: const InputDecoration(labelText: 'Full name'), validator: (v) => (v ?? '').trim().length < 2 ? 'Enter your name' : null), const SizedBox(height: 14)],
        TextFormField(controller: _email, keyboardType: TextInputType.emailAddress, autofillHints: const [AutofillHints.email], decoration: const InputDecoration(labelText: 'Email address'), validator: (v) => (v ?? '').contains('@') ? null : 'Enter a valid email address'),
        const SizedBox(height: 14),
        TextFormField(controller: _password, obscureText: true, autofillHints: const [AutofillHints.password], decoration: const InputDecoration(labelText: 'Password'), validator: (v) => (v ?? '').length < (_register ? 8 : 1) ? (_register ? 'Password must be at least 8 characters' : 'Enter your password') : null),
        const SizedBox(height: 22),
        if (_error != null || widget.error != null) ...[Text(_error ?? widget.error!, style: const TextStyle(color: AppColors.danger, fontSize: 13)), const SizedBox(height: 12)],
        SizedBox(height: 52, child: ElevatedButton(onPressed: _busy ? null : _submit, child: _busy ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.background)) : Text(_register ? 'Create account' : 'Sign in'))),
        const SizedBox(height: 12),
        TextButton(onPressed: _busy ? null : () => setState(() { _register = !_register; _error = null; }), child: Text(_register ? 'Already have an account? Sign in' : 'Create an account')),
      ]))),
    ))),
  );
  Future<void> _submit() async {
    if (!_form.currentState!.validate()) return;
    setState(() { _busy = true; _error = null; });
    try { final user = _register ? await widget.api.register(_name.text.trim(), _email.text.trim(), _password.text) : await widget.api.signIn(_email.text.trim(), _password.text); widget.onSuccess(user); }
    on ApiException catch (e) { setState(() => _error = e.message); }
    catch (_) { setState(() => _error = 'Sign-in could not be completed. Please try again.'); }
    finally { if (mounted) setState(() => _busy = false); }
  }
}

// ───────────────────────────── Home ─────────────────────────────

String? _armingLabel(String state) => switch (state) {
  'DISARMED' => 'Disarmed',
  'ARMED_HOME' => 'Armed · Home',
  'ARMED_AWAY' => 'Armed · Away',
  _ => null,
};

class _HomePage extends StatelessWidget {
  final MonitoringSnapshot? snapshot; final String? error; final Map<String, dynamic>? property; final bool owner; final ValueChanged<String> onSelectProperty; final VoidCallback onViewSensors; final VoidCallback? onOpenPair; final VoidCallback onOpenAlerts; final Future<void> Function(Map<String, dynamic>) onAck; final Future<void> Function() onRefresh; final Future<void> Function(String) onSetArming;
  const _HomePage({required this.snapshot, required this.error, required this.property, required this.owner, required this.onSelectProperty, required this.onViewSensors, required this.onOpenPair, required this.onOpenAlerts, required this.onAck, required this.onRefresh, required this.onSetArming});
  @override
  Widget build(BuildContext context) {
    final props = snapshot?.properties ?? const <Map<String, dynamic>>[];
    final currentPropertyId = property?['id']?.toString();
    final selectedProperty = props.isEmpty ? null : props.firstWhere((p) => currentPropertyId != null && p['id']?.toString() == currentPropertyId, orElse: () => props.first);
    final devices = _propertyDevices(snapshot, property);
    final online = devices.where((d) => d['isOnline'] == true).length;
    final incidents = (snapshot?.incidents ?? const <Map<String, dynamic>>[]).where((a) => a['propertyId']?.toString() == currentPropertyId && a['status']?.toString() == 'ACTIVE').toList();
    // The most severe active incident leads; any others are summarised beneath it.
    final lead = incidents.isEmpty ? null : incidents.firstWhere((a) => a['severity'] == 'CRITICAL', orElse: () => incidents.first);
    final shown = devices.take(3).toList();

    return RefreshIndicator(color: AppColors.primary, onRefresh: onRefresh, child: ListView(
      physics: const AlwaysScrollableScrollPhysics(), // the page can now be shorter than the screen; keep pull-to-refresh working
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 28),
      children: [
        _PropertyHeader(props: props, property: property, onSelect: onSelectProperty),
        if (error != null) ...[const SizedBox(height: 8), Text(error!, style: const TextStyle(color: AppColors.warning, fontSize: 12))],
        const SizedBox(height: 16),
        _StatusBanner(lead: lead, more: incidents.length - 1, deviceCount: devices.length, online: online, onAck: () { if (lead != null) onAck(lead); }, onOpenAlerts: onOpenAlerts),
        if (selectedProperty != null) ...[const SizedBox(height: 12), _ArmingCard(current: selectedProperty['armingState']?.toString() ?? 'DISARMED', owner: owner, onSelect: onSetArming)],
        const SizedBox(height: 26),
        Row(children: [
          Expanded(child: Text.rich(TextSpan(children: [
            const TextSpan(text: 'Sensors', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: AppColors.textPrimary)),
            if (devices.isNotEmpty) TextSpan(text: '   $online of ${devices.length} online', style: const TextStyle(fontSize: 13, color: AppColors.muted)),
          ]), maxLines: 1, overflow: TextOverflow.ellipsis)),
          if (devices.isNotEmpty && onOpenPair != null) TextButton.icon(onPressed: onOpenPair, icon: const Icon(Icons.add, size: 18), label: const Text('Pair')),
          if (devices.isNotEmpty) TextButton(onPressed: onViewSensors, child: const Text('View all')),
        ]),
        const SizedBox(height: 8),
        if (devices.isEmpty)
          _EmptyState(title: 'No sensors connected', message: 'Paired devices will appear here when available.', action: onOpenPair == null ? null : OutlinedButton(onPressed: onOpenPair, child: const Text('Pair a device')))
        else
          _Card(padding: EdgeInsets.zero, child: Column(children: [
            for (var i = 0; i < shown.length; i++) ...[
              if (i > 0) const Divider(height: 1, color: AppColors.border),
              _SensorRow(device: shown[i], reading: snapshot?.readings[shown[i]['id']?.toString()]),
            ],
          ])),
        if (devices.length > 3) TextButton(onPressed: onViewSensors, child: Text('View ${devices.length - 3} more devices')),
        if (snapshot == null) const Padding(padding: EdgeInsets.only(top: 24), child: Center(child: CircularProgressIndicator(color: AppColors.primary))),
      ],
    ));
  }
}

/// Context, not content: the property name is the page title. A dropdown only
/// appears when there is more than one property to switch between.
class _PropertyHeader extends StatelessWidget {
  final List<Map<String, dynamic>> props; final Map<String, dynamic>? property; final ValueChanged<String> onSelect;
  const _PropertyHeader({required this.props, required this.property, required this.onSelect});
  @override
  Widget build(BuildContext context) {
    final style = GoogleFonts.inter(fontSize: 24, fontWeight: FontWeight.w700, letterSpacing: -.6, color: AppColors.textPrimary);
    final currentId = property?['id']?.toString();
    final value = props.any((p) => p['id']?.toString() == currentId) ? currentId : (props.isEmpty ? null : props.first['id']?.toString());
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (props.length > 1)
        DropdownButtonHideUnderline(child: DropdownButton<String>(
          isExpanded: true,
          value: value,
          dropdownColor: AppColors.background,
          borderRadius: BorderRadius.circular(12),
          icon: const Icon(Icons.keyboard_arrow_down, color: AppColors.muted),
          selectedItemBuilder: (_) => props.map((p) => Align(alignment: Alignment.centerLeft, child: Text(p['name']?.toString() ?? 'Property', maxLines: 1, overflow: TextOverflow.ellipsis, style: style))).toList(),
          items: props.map((p) => DropdownMenuItem<String>(value: p['id'].toString(), child: Text(p['name']?.toString() ?? 'Property', overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 16, color: AppColors.textPrimary)))).toList(),
          onChanged: (v) { if (v != null) onSelect(v); },
        ))
      else
        Text(property?['name']?.toString() ?? 'PropertyGuard', maxLines: 1, overflow: TextOverflow.ellipsis, style: style),
      if (property != null) Padding(padding: const EdgeInsets.only(top: 2), child: Text(property!['address']?.toString() ?? 'Address not provided', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: AppColors.muted, fontSize: 13))),
    ]);
  }
}

/// One card for "is the property safe?". It stays compact while nothing is
/// wrong and grows into the incident card (with Acknowledge) when something is.
class _StatusBanner extends StatelessWidget {
  final Map<String, dynamic>? lead; final int more; final int deviceCount; final int online; final VoidCallback onAck; final VoidCallback onOpenAlerts;
  const _StatusBanner({required this.lead, required this.more, required this.deviceCount, required this.online, required this.onAck, required this.onOpenAlerts});
  @override
  Widget build(BuildContext context) {
    final item = lead;
    if (item == null) {
      final offline = deviceCount - online;
      final blind = deviceCount == 0 || offline > 0;
      final note = deviceCount == 0 ? 'No sensors connected yet' : offline > 0 ? '$offline of $deviceCount sensors offline' : 'All systems operating normally';
      return _Card(
        borderColor: AppColors.primary.withValues(alpha: .45),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: Row(children: [
          const Icon(Icons.check_circle_outline, color: AppColors.primary, size: 30),
          const SizedBox(width: 14),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Safe', style: GoogleFonts.inter(color: AppColors.primary, fontSize: 20, fontWeight: FontWeight.w700, letterSpacing: -.3)),
            const SizedBox(height: 2),
            Text(note, style: TextStyle(color: blind ? AppColors.warning : AppColors.textSecondary, fontSize: 13)),
          ])),
        ]),
      );
    }
    final color = _severityColor(item['severity']);
    final critical = item['severity'] == 'CRITICAL';
    final type = item['hazardType']?.toString() ?? 'HAZARD';
    return _Card(
      borderColor: color, borderWidth: 1.5,
      padding: const EdgeInsets.all(18),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Icon(critical ? Icons.error_outline : Icons.warning_amber_rounded, color: color, size: 30),
          const SizedBox(width: 12),
          Expanded(child: Text(critical ? 'Critical hazard' : 'Warning', style: GoogleFonts.inter(color: color, fontSize: 24, fontWeight: FontWeight.w800, letterSpacing: -.5))),
        ]),
        const SizedBox(height: 14),
        Text(item['details']?.toString() ?? _hazardLabel(type), style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: AppColors.textPrimary)),
        const SizedBox(height: 5),
        Text('${_triggerText(type, item['readingValue'])}  ·  ${_dateLabel(item['startedAt'])}', style: const TextStyle(color: AppColors.textSecondary, fontSize: 13)),
        const SizedBox(height: 16),
        SizedBox(width: double.infinity, height: 48, child: ElevatedButton(onPressed: onAck, style: ElevatedButton.styleFrom(backgroundColor: color, foregroundColor: AppColors.background), child: const Text('Acknowledge'))),
        if (more > 0) InkWell(
          onTap: onOpenAlerts,
          child: Padding(padding: const EdgeInsets.only(top: 14), child: Row(children: [
            Expanded(child: Text('$more more active ${more == 1 ? 'alert' : 'alerts'}', style: TextStyle(color: color, fontSize: 13, fontWeight: FontWeight.w600))),
            Icon(Icons.chevron_right, color: color, size: 18),
          ])),
        ),
      ]),
    );
  }
}

/// A control used occasionally: one compact row plus a one-line consequence.
class _ArmingCard extends StatelessWidget {
  final String current; final bool owner; final Future<void> Function(String) onSelect;
  const _ArmingCard({required this.current, required this.owner, required this.onSelect});
  @override
  Widget build(BuildContext context) {
    const options = <(String, String)>[('DISARMED', 'Disarm'), ('ARMED_HOME', 'Arm home'), ('ARMED_AWAY', 'Arm away')];
    final effect = switch (current) {
      'ARMED_HOME' => 'Motion raises a warning.',
      'ARMED_AWAY' => 'Motion raises a critical intrusion alert.',
      _ => 'Motion is ignored.',
    };
    return _Card(padding: const EdgeInsets.all(14), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Text('Security mode', style: TextStyle(color: AppColors.textPrimary, fontSize: 14, fontWeight: FontWeight.w600)),
      const SizedBox(height: 10),
      Row(children: options.map((o) {
        final (value, label) = o;
        final active = current == value;
        return Expanded(child: Padding(
          padding: EdgeInsets.only(right: value == 'ARMED_AWAY' ? 0 : 8),
          child: InkWell(
            onTap: active ? null : () => onSelect(value),
            borderRadius: BorderRadius.circular(10),
            child: Container(
              height: 44, alignment: Alignment.center,
              decoration: BoxDecoration(borderRadius: BorderRadius.circular(10), border: Border.all(color: active ? AppColors.primary : AppColors.border, width: active ? 1.5 : 1)),
              child: Text(label, style: TextStyle(color: active ? AppColors.primary : AppColors.textSecondary, fontSize: 13, fontWeight: FontWeight.w600)),
            ),
          ),
        ));
      }).toList()),
      const SizedBox(height: 10),
      Text(owner ? effect : '$effect Only the property owner can change this.', style: const TextStyle(color: AppColors.muted, fontSize: 12)),
    ]));
  }
}

/// A glance at one device: name, online state and three live readings.
/// Readings use the same thresholds as the gauges and go grey when offline.
class _SensorRow extends StatelessWidget {
  final Map<String, dynamic> device; final Map<String, dynamic>? reading; const _SensorRow({required this.device, required this.reading});
  @override
  Widget build(BuildContext context) {
    final m = _metrics(reading);
    final online = device['isOnline'] == true;
    final flame = m['flameDetected'] == true;
    Color tone(Color c) => online ? c : AppColors.muted;
    return Padding(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        _StatusDot(color: online ? AppColors.primary : AppColors.muted, size: 8),
        const SizedBox(width: 10),
        Expanded(child: Text(device['name']?.toString() ?? device['id']?.toString() ?? 'Sensor device', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 15, color: AppColors.textPrimary))),
        const SizedBox(width: 8),
        Text(online ? 'Online' : 'Offline', style: TextStyle(color: online ? AppColors.textSecondary : AppColors.muted, fontSize: 12)),
      ]),
      const SizedBox(height: 8),
      Padding(padding: const EdgeInsets.only(left: 18), child: Row(children: [
        Expanded(flex: 4, child: _Reading('Smoke', m['smokePpm'], tone(_levelColor(m['smokePpm'], 300, 150)))),
        Expanded(flex: 4, child: _Reading('LPG', m['gasPpm'], tone(_levelColor(m['gasPpm'], 200, 100)))),
        Expanded(flex: 5, child: _Reading('Flame', flame ? 'Detected' : 'Clear', tone(flame ? AppColors.danger : AppColors.primary))),
      ])),
    ]));
  }
}

class _Reading extends StatelessWidget {
  final String label; final dynamic value; final Color color; const _Reading(this.label, this.value, this.color);
  @override
  Widget build(BuildContext context) => Text.rich(TextSpan(children: [
    TextSpan(text: '$label ', style: const TextStyle(color: AppColors.muted, fontSize: 12)),
    TextSpan(text: value is num ? value.toDouble().toStringAsFixed(1) : value?.toString() ?? '—', style: TextStyle(color: color, fontSize: 13, fontWeight: FontWeight.w600)),
  ]), maxLines: 1, overflow: TextOverflow.ellipsis);
}

// ───────────────────────────── Sensors ─────────────────────────────

class _SensorsPage extends StatelessWidget {
  final MonitoringSnapshot? snapshot; final Map<String, dynamic>? property;
  const _SensorsPage({required this.snapshot, required this.property});
  @override
  Widget build(BuildContext context) {
    final devices = _propertyDevices(snapshot, property);
    return Scaffold(backgroundColor: AppColors.background, appBar: AppBar(title: const Text('Sensors')), body: ListView(padding: const EdgeInsets.fromLTRB(20, 8, 20, 28), children: [
      Text(property?['name']?.toString() ?? 'All paired devices', style: const TextStyle(color: AppColors.textSecondary)),
      const SizedBox(height: 18),
      if (devices.isEmpty) const _EmptyState(title: 'No paired devices', message: 'Device telemetry will appear when sensors are connected.') else ...devices.map((d) => Padding(padding: const EdgeInsets.only(bottom: 14), child: _DetailedDeviceCard(device: d, reading: snapshot?.readings[d['id']?.toString()]))),
    ]));
  }
}

class _DetailedDeviceCard extends StatelessWidget {
  final Map<String, dynamic> device; final Map<String, dynamic>? reading; const _DetailedDeviceCard({required this.device, required this.reading});
  @override
  Widget build(BuildContext context) {
    final m = _metrics(reading); final online = device['isOnline'] == true; final flame = m['flameDetected'] == true;
    return _Card(padding: const EdgeInsets.all(18), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        Expanded(child: Text(device['name']?.toString() ?? device['id']?.toString() ?? 'Device', overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 17, color: AppColors.textPrimary))),
        const SizedBox(width: 8),
        _Tag(online ? 'Online' : 'Offline', online ? AppColors.primary : AppColors.muted),
      ]),
      const SizedBox(height: 5),
      Text(device['id']?.toString() ?? '', overflow: TextOverflow.ellipsis, style: const TextStyle(color: AppColors.textSecondary, fontSize: 12)),
      const SizedBox(height: 3),
      Text('Last updated ${_dateLabel(reading?['recordedAt'] ?? device['lastSeenAt'])}', style: const TextStyle(color: AppColors.muted, fontSize: 11)),
      const SizedBox(height: 22),
      _Gauge(label: 'Smoke level (ppm)', value: m['smokePpm'], threshold: 300, warning: 150),
      const SizedBox(height: 20),
      _Gauge(label: 'LPG level (ppm)', value: m['gasPpm'], threshold: 200, warning: 100),
      const SizedBox(height: 20),
      const Divider(height: 1, color: AppColors.border),
      const SizedBox(height: 14),
      Row(children: [
        const Expanded(child: Text('Flame sensor', style: TextStyle(color: AppColors.textSecondary, fontSize: 13))),
        Text(flame ? 'Flame detected' : 'Clear', style: TextStyle(color: flame ? AppColors.danger : AppColors.primary, fontWeight: FontWeight.w700, fontSize: 14)),
      ]),
    ]));
  }
}

class _Gauge extends StatelessWidget {
  final String label; final dynamic value; final double threshold; final double warning; const _Gauge({required this.label, required this.value, required this.threshold, required this.warning});
  @override
  Widget build(BuildContext context) {
    final n = value is num ? value.toDouble() : null;
    final color = _levelColor(value, threshold, warning);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
        Expanded(child: Text(label, style: const TextStyle(color: AppColors.textSecondary, fontSize: 13))),
        Text(n == null ? '—' : n.toStringAsFixed(1), style: TextStyle(color: color, fontSize: 26, fontWeight: FontWeight.w700, letterSpacing: -.6)),
      ]),
      const SizedBox(height: 9),
      ClipRRect(borderRadius: BorderRadius.circular(5), child: LinearProgressIndicator(value: n == null ? 0 : (n / (threshold * 1.5)).clamp(0, 1), minHeight: 5, backgroundColor: AppColors.border, valueColor: AlwaysStoppedAnimation(color))),
    ]);
  }
}

// ───────────────────────────── Alerts ─────────────────────────────

class _AlertsPage extends StatefulWidget {
  final List<Map<String, dynamic>> incidents; final List<Map<String, dynamic>> properties; final Future<void> Function(Map<String, dynamic>) onAck;
  const _AlertsPage({required this.incidents, required this.properties, required this.onAck});
  @override State<_AlertsPage> createState() => _AlertsPageState();
}
class _AlertsPageState extends State<_AlertsPage> {
  String _filter = 'All'; String? _property;
  @override
  Widget build(BuildContext context) {
    final rows = widget.incidents.where((item) {
      final severity = item['severity']?.toString();
      final matchesSeverity = _filter == 'All' || (_filter == 'Warning' ? severity == 'WARNING' : severity == 'CRITICAL');
      return matchesSeverity && (_property == null || item['propertyId']?.toString() == _property);
    }).toList()..sort((a, b) => _date(b['startedAt']).compareTo(_date(a['startedAt'])));
    // Open incidents need a decision, so they get full cards. Everything else is reference and gets compact rows.
    final open = rows.where((i) => i['status'] == 'ACTIVE').toList();
    final past = rows.where((i) => i['status'] != 'ACTIVE').toList();
    return ListView(padding: const EdgeInsets.fromLTRB(20, 22, 20, 28), children: [
      const _PageTitle('Alerts'),
      const SizedBox(height: 16),
      Wrap(spacing: 8, children: ['All', 'Warning', 'Critical'].map((x) => ChoiceChip(
        label: Text(x), selected: _filter == x, onSelected: (_) => setState(() => _filter = x),
        showCheckmark: false, selectedColor: AppColors.background, backgroundColor: AppColors.background,
        side: BorderSide(color: _filter == x ? AppColors.primary : AppColors.border),
        labelStyle: TextStyle(color: _filter == x ? AppColors.primary : AppColors.textSecondary, fontWeight: FontWeight.w600),
      )).toList()),
      if (widget.properties.length > 1) ...[
        const SizedBox(height: 12),
        DropdownButtonFormField<String?>(
          isExpanded: true, value: _property, dropdownColor: AppColors.background,
          decoration: const InputDecoration(labelText: 'Filter by property'),
          items: [
            const DropdownMenuItem<String?>(value: null, child: Text('All properties')),
            ...widget.properties.map((p) => DropdownMenuItem<String?>(value: p['id']?.toString(), child: Text(p['name']?.toString() ?? 'Property', overflow: TextOverflow.ellipsis))),
          ],
          onChanged: (v) => setState(() => _property = v),
        ),
      ],
      const SizedBox(height: 20),
      if (rows.isEmpty)
        const _EmptyState(title: 'No matching alerts', message: 'New incidents will be listed here in chronological order.')
      else ...[
        if (open.isNotEmpty) ...[
          _SectionTitle('Needs attention', trailing: Text('${open.length}', style: const TextStyle(color: AppColors.muted, fontSize: 13))),
          const SizedBox(height: 10),
          ...open.map((item) => Padding(padding: const EdgeInsets.only(bottom: 10), child: _IncidentCard(item: item, properties: widget.properties, onAck: () => widget.onAck(item)))),
        ],
        if (past.isNotEmpty) ...[
          SizedBox(height: open.isEmpty ? 0 : 16),
          const _SectionTitle('History'),
          const SizedBox(height: 10),
          _Card(padding: EdgeInsets.zero, child: Column(children: [
            for (var i = 0; i < past.length; i++) ...[
              if (i > 0) const Divider(height: 1, color: AppColors.border),
              _HistoryRow(item: past[i], properties: widget.properties),
            ],
          ])),
        ],
      ],
    ]);
  }
}

/// An incident that still needs acknowledging.
class _IncidentCard extends StatelessWidget {
  final Map<String, dynamic> item; final List<Map<String, dynamic>> properties; final VoidCallback onAck;
  const _IncidentCard({required this.item, required this.properties, required this.onAck});
  @override
  Widget build(BuildContext context) {
    final color = _severityColor(item['severity']);
    final type = item['hazardType']?.toString() ?? 'HAZARD';
    return _Card(borderColor: color.withValues(alpha: .6), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        _StatusDot(color: color, size: 8),
        const SizedBox(width: 9),
        Expanded(child: Text(_hazardLabel(type), overflow: TextOverflow.ellipsis, style: TextStyle(color: color, fontWeight: FontWeight.w700, fontSize: 15))),
        const SizedBox(width: 8),
        _Tag(item['severity'] == null ? '—' : _hazardLabel(item['severity']), color),
      ]),
      const SizedBox(height: 10),
      Text(_propertyName(properties, item), style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w500, color: AppColors.textPrimary)),
      const SizedBox(height: 4),
      Text('${_triggerText(type, item['readingValue'])}  ·  ${_dateLabel(item['startedAt'])}', style: const TextStyle(color: AppColors.textSecondary, fontSize: 12)),
      const SizedBox(height: 12),
      Align(alignment: Alignment.centerRight, child: SizedBox(height: 38, child: OutlinedButton(onPressed: onAck, style: OutlinedButton.styleFrom(foregroundColor: color, side: BorderSide(color: color)), child: const Text('Acknowledge')))),
    ]));
  }
}

/// A closed incident: three quiet lines, severity kept as a coloured dot.
class _HistoryRow extends StatelessWidget {
  final Map<String, dynamic> item; final List<Map<String, dynamic>> properties;
  const _HistoryRow({required this.item, required this.properties});
  @override
  Widget build(BuildContext context) {
    final type = item['hazardType']?.toString() ?? 'HAZARD';
    final by = item['acknowledgedBy'] == null ? null : (item['userAck'] is Map ? item['userAck']['name'] ?? item['acknowledgedBy'] : item['acknowledgedBy']);
    return Padding(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13), child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(padding: const EdgeInsets.only(top: 5), child: _StatusDot(color: _severityColor(item['severity']), size: 8)),
      const SizedBox(width: 12),
      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(child: Text(_hazardLabel(type), overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: AppColors.textPrimary))),
          const SizedBox(width: 8),
          Text(item['status'] == 'RESOLVED' ? 'Resolved' : 'Acknowledged', style: const TextStyle(color: AppColors.muted, fontSize: 12)),
        ]),
        const SizedBox(height: 3),
        Text('${_propertyName(properties, item)}  ·  ${_triggerText(type, item['readingValue'])}', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: AppColors.textSecondary, fontSize: 12)),
        const SizedBox(height: 2),
        Text(by == null ? _dateLabel(item['startedAt']) : '${_dateLabel(item['startedAt'])}  ·  by $by', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: AppColors.muted, fontSize: 12)),
      ])),
    ]));
  }
}

// ───────────────────────────── Pair device ─────────────────────────────

class _PairPage extends StatefulWidget {
  final ApiService api; final List<Map<String, dynamic>> properties;
  const _PairPage({required this.api, required this.properties});
  @override State<_PairPage> createState() => _PairPageState();
}
class _PairPageState extends State<_PairPage> {
  final _token = TextEditingController(); String? _propertyId; bool _busy = false;
  @override
  Widget build(BuildContext context) => Scaffold(backgroundColor: AppColors.background, appBar: AppBar(title: const Text('Pair device')), body: ListView(padding: const EdgeInsets.fromLTRB(20, 8, 20, 28), children: [
    Container(height: 260, clipBehavior: Clip.antiAlias, decoration: BoxDecoration(borderRadius: BorderRadius.circular(16), border: Border.all(color: AppColors.border)), child: Stack(children: [Positioned.fill(child: MobileScanner(onDetect: _capture)), const _Corner(top: true, left: true), const _Corner(top: true, left: false), const _Corner(top: false, left: true), const _Corner(top: false, left: false)])),
    const SizedBox(height: 14),
    const Text("Scan the device's pairing QR code.", textAlign: TextAlign.center, style: TextStyle(color: AppColors.textSecondary, fontSize: 14)),
    const SizedBox(height: 24),
    const Row(children: [Expanded(child: Divider(color: AppColors.border)), Padding(padding: EdgeInsets.symmetric(horizontal: 14), child: Text('or enter it manually', style: TextStyle(color: AppColors.muted, fontSize: 12))), Expanded(child: Divider(color: AppColors.border))]),
    const SizedBox(height: 22),
    TextField(controller: _token, decoration: const InputDecoration(labelText: 'Pairing token')),
    const SizedBox(height: 14),
    DropdownButtonFormField<String>(
      isExpanded: true, value: _propertyId, dropdownColor: AppColors.background,
      decoration: const InputDecoration(labelText: 'Target property'),
      items: widget.properties.map((p) => DropdownMenuItem<String>(value: p['id']?.toString(), child: Text(p['name']?.toString() ?? 'Property', overflow: TextOverflow.ellipsis))).toList(),
      onChanged: (v) => setState(() => _propertyId = v),
    ),
    const SizedBox(height: 20),
    SizedBox(height: 52, child: ElevatedButton(onPressed: _busy ? null : _pair, child: Text(_busy ? 'Pairing…' : 'Pair device'))),
    const SizedBox(height: 14),
    const Text('The QR pairing token is single-use and expires after 48 hours.', style: TextStyle(color: AppColors.muted, fontSize: 12, height: 1.5)),
  ]));

  void _capture(BarcodeCapture capture) {
    if (_token.text.isNotEmpty || capture.barcodes.isEmpty) return;
    final raw = capture.barcodes.first.rawValue;
    if (raw == null || raw.isEmpty) return;
    var pairingToken = raw;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map && decoded['pairingToken'] != null) pairingToken = decoded['pairingToken'].toString();
    } catch (_) {
      // A plain-text QR payload is also accepted as the pairing token.
    }
    setState(() => _token.text = pairingToken);
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Pairing token scanned.')));
  }

  Future<void> _pair() async {
    if (_token.text.trim().isEmpty || _propertyId == null) { ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Enter a pairing token and select a property.'))); return; }
    setState(() => _busy = true);
    try {
      final result = await widget.api.claimDevice(pairingToken: _token.text.trim(), propertyId: _propertyId!);
      if (!mounted) return;
      final device = result['device'] is Map ? Map<String, dynamic>.from(result['device'] as Map) : const <String, dynamic>{};
      await showDialog<void>(context: context, builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.background, shape: _dialogShape,
        title: const Text('Device paired'),
        content: Text('${device['name'] ?? device['id'] ?? 'Your device'} is now connected to the selected property.'),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Done'))],
      ));
      if (mounted) Navigator.pop(context);
    } on ApiException catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message), backgroundColor: AppColors.surfaceRaised));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }
}

class _Corner extends StatelessWidget {
  final bool top; final bool left; const _Corner({required this.top, required this.left});
  @override
  Widget build(BuildContext context) {
    const side = BorderSide(color: AppColors.primary, width: 2);
    return Positioned(top: top ? 17 : null, bottom: top ? null : 17, left: left ? 17 : null, right: left ? null : 17, child: SizedBox(width: 27, height: 27, child: DecoratedBox(decoration: BoxDecoration(border: Border(top: top ? side : BorderSide.none, bottom: top ? BorderSide.none : side, left: left ? side : BorderSide.none, right: left ? BorderSide.none : side)))));
  }
}

// ───────────────────────────── Access ─────────────────────────────

class _AccessPage extends StatefulWidget {
  final ApiService api; final Map<String, dynamic>? property; final bool owner;
  const _AccessPage({required this.api, required this.property, required this.owner});
  @override State<_AccessPage> createState() => _AccessPageState();
}
class _AccessPageState extends State<_AccessPage> {
  List<Map<String, dynamic>> _delegates = const [];
  bool _loading = true;
  String? _error;
  String? get _propertyId => widget.property?['id']?.toString();
  @override void initState() { super.initState(); _load(); }
  Future<void> _load() async {
    if (_propertyId == null || !widget.owner) { setState(() => _loading = false); return; }
    setState(() { _loading = true; _error = null; });
    try { _delegates = await widget.api.delegates(_propertyId!); }
    on ApiException catch (e) { _error = e.message; }
    finally { if (mounted) setState(() => _loading = false); }
  }

  Widget _delegateCard(Map<String, dynamic> delegate) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: _Card(child: Row(children: [
      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(delegate['name']?.toString() ?? 'Account', style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: AppColors.textPrimary)),
        const SizedBox(height: 4),
        Text(delegate['email']?.toString() ?? '', overflow: TextOverflow.ellipsis, style: const TextStyle(color: AppColors.textSecondary, fontSize: 13)),
      ])),
      TextButton(onPressed: () => _revoke(delegate), style: TextButton.styleFrom(foregroundColor: AppColors.danger), child: const Text('Revoke')),
    ])),
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: AppColors.background,
    appBar: AppBar(title: const Text('Property access')),
    body: ListView(padding: const EdgeInsets.fromLTRB(20, 8, 20, 28), children: [
      Text(widget.property?['name']?.toString() ?? 'No property selected', style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: AppColors.textPrimary)),
      const SizedBox(height: 4),
      Text(widget.property?['address']?.toString() ?? 'Address not provided', style: const TextStyle(color: AppColors.textSecondary, fontSize: 14)),
      const SizedBox(height: 26),
      const _SectionTitle('Authorized delegates'),
      const SizedBox(height: 6),
      const Text('Delegates can view property alerts and sensor readings but cannot add properties, pair devices or manage access permissions.', style: TextStyle(color: AppColors.textSecondary, fontSize: 13, height: 1.45)),
      const SizedBox(height: 14),
      if (_loading) const Center(child: Padding(padding: EdgeInsets.all(24), child: CircularProgressIndicator(color: AppColors.primary)))
      else if (_error != null) _EmptyState(title: 'Could not load delegates', message: _error!)
      else if (_delegates.isEmpty) const _EmptyState(title: 'No authorized delegates', message: 'Add a registered account to share monitoring access.')
        else ...[for (final delegate in _delegates) _delegateCard(delegate)],
      if (widget.owner) ...[
        const SizedBox(height: 10),
        SizedBox(height: 50, child: ElevatedButton(onPressed: _loading ? null : _add, child: const Text('Add delegate'))),
      ] else const Padding(padding: EdgeInsets.only(top: 16), child: Text('Access management is limited to authorized property owners.', style: TextStyle(color: AppColors.muted, fontSize: 12))),
    ]),
  );

  Future<void> _add() async {
    final email = TextEditingController();
    final ok = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(backgroundColor: AppColors.background, shape: _dialogShape, title: const Text('Add delegate'), content: TextField(controller: email, keyboardType: TextInputType.emailAddress, decoration: const InputDecoration(labelText: 'Account email')), actions: [TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')), TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Add'))]));
    if (ok != true || email.text.trim().isEmpty || _propertyId == null) return;
    try { await widget.api.addDelegate(_propertyId!, email.text.trim()); await _load(); if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Delegate access added.'))); }
    on ApiException catch (e) { if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message), backgroundColor: AppColors.surfaceRaised)); }
  }

  Future<void> _revoke(Map<String, dynamic> delegate) async {
    final confirmed = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(backgroundColor: AppColors.background, shape: _dialogShape, title: const Text('Revoke delegate access?'), content: Text('${delegate['name'] ?? delegate['email']} will no longer be able to view this property.'), actions: [TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')), TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Revoke', style: TextStyle(color: AppColors.danger)))]));
    if (confirmed != true || _propertyId == null) return;
    try { await widget.api.revokeDelegate(_propertyId!, delegate['id'].toString()); await _load(); if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Delegate access revoked.'))); }
    on ApiException catch (e) { if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message), backgroundColor: AppColors.surfaceRaised)); }
  }
}

// ───────────────────────────── Settings ─────────────────────────────

class _SettingsPage extends StatelessWidget {
  final Map<String, dynamic> user; final bool owner; final VoidCallback onSignOut; final VoidCallback onManageAccess; final VoidCallback? onAddProperty; final bool notifications; final ValueChanged<bool> onNotifications;
  const _SettingsPage({required this.user, required this.owner, required this.onSignOut, required this.onManageAccess, required this.onAddProperty, required this.notifications, required this.onNotifications});
  @override
  Widget build(BuildContext context) => ListView(padding: const EdgeInsets.fromLTRB(20, 22, 20, 30), children: [
    const _PageTitle('Settings'),
    const SizedBox(height: 20),
    _Card(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _InfoLine(label: 'Full name', value: user['name']?.toString() ?? '—'),
      const Divider(height: 22, color: AppColors.border),
      _InfoLine(label: 'Email address', value: user['email']?.toString() ?? '—'),
      const Divider(height: 22, color: AppColors.border),
      _InfoLine(label: 'Account role', value: user['role']?.toString() ?? '—'),
    ])),
    const SizedBox(height: 12),
    _Card(child: Row(children: [
      const Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Push notifications', style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: AppColors.textPrimary)),
        SizedBox(height: 5),
        Text('Receive real-time property hazard alerts.', style: TextStyle(color: AppColors.textSecondary, fontSize: 12)),
      ])),
      Switch(value: notifications, activeTrackColor: AppColors.primary, onChanged: onNotifications),
    ])),
    const Padding(padding: EdgeInsets.only(top: 8, left: 2), child: Text('Enable notifications after Firebase app settings are supplied for this build.', style: TextStyle(color: AppColors.muted, fontSize: 12))),
    if (owner) ...[
      const SizedBox(height: 20),
      _SettingsAction(title: 'Authorized delegates', icon: Icons.group_outlined, onTap: onManageAccess),
      _SettingsAction(title: 'Add property', icon: Icons.add, onTap: onAddProperty),
    ],
    const SizedBox(height: 28),
    SizedBox(height: 48, child: OutlinedButton(
      onPressed: () => showDialog<void>(context: context, builder: (ctx) => AlertDialog(backgroundColor: AppColors.background, shape: _dialogShape, title: const Text('Sign out?'), content: const Text('You will need to sign in again to monitor this account.'), actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')), TextButton(onPressed: () { Navigator.pop(ctx); onSignOut(); }, child: const Text('Sign out', style: TextStyle(color: AppColors.danger)))])),
      style: OutlinedButton.styleFrom(foregroundColor: AppColors.danger, side: const BorderSide(color: AppColors.danger)),
      child: const Text('Sign out'),
    )),
  ]);
}

class _InfoLine extends StatelessWidget {
  final String label, value; const _InfoLine({required this.label, required this.value});
  @override
  Widget build(BuildContext context) => Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
    SizedBox(width: 110, child: Text(label, style: const TextStyle(color: AppColors.textSecondary, fontSize: 13))),
    Expanded(child: Text(value, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: AppColors.textPrimary))),
  ]);
}

class _SettingsAction extends StatelessWidget {
  final String title; final IconData icon; final VoidCallback? onTap; const _SettingsAction({required this.title, required this.icon, required this.onTap});
  @override
  Widget build(BuildContext context) => InkWell(onTap: onTap, child: Container(
    height: 54,
    decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: AppColors.border))),
    child: Row(children: [
      Icon(icon, color: AppColors.textSecondary, size: 20),
      const SizedBox(width: 14),
      Expanded(child: Text(title, style: const TextStyle(color: AppColors.textPrimary, fontSize: 15))),
      const Icon(Icons.chevron_right, color: AppColors.muted, size: 20),
    ]),
  ));
}

// ───────────────────────────── States & helpers ─────────────────────────────

class _EmptyState extends StatelessWidget {
  final String title, message; final Widget? action;
  const _EmptyState({required this.title, required this.message, this.action});
  @override
  Widget build(BuildContext context) => _Card(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    Text(title, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: AppColors.textPrimary)),
    const SizedBox(height: 6),
    Text(message, style: const TextStyle(color: AppColors.textSecondary, fontSize: 13, height: 1.45)),
    if (action != null) ...[const SizedBox(height: 14), action!],
  ]));
}

class _ErrorState extends StatelessWidget {
  final String message; final VoidCallback retry; const _ErrorState({required this.message, required this.retry});
  @override
  Widget build(BuildContext context) => Center(child: Padding(padding: const EdgeInsets.all(24), child: Column(mainAxisSize: MainAxisSize.min, children: [
    Text(message, textAlign: TextAlign.center, style: const TextStyle(color: AppColors.textSecondary)),
    const SizedBox(height: 16),
    OutlinedButton(onPressed: retry, child: const Text('Try again')),
  ])));
}

List<Map<String, dynamic>> _propertyDevices(MonitoringSnapshot? snapshot, Map<String, dynamic>? property) {
  final rows = snapshot?.devices ?? const <Map<String, dynamic>>[];
  if (property == null) return rows;
  final embedded = property['zones'] is List ? (property['zones'] as List).whereType<Map>().toList() : const <Map>[];
  final fetched = snapshot?.zonesByProperty[property['id']?.toString()] ?? const <Map<String, dynamic>>[];
  final zones = embedded.isNotEmpty ? embedded : fetched;
  final propertyZones = zones.map((z) => z['id']?.toString()).toSet();
  return rows.where((d) => propertyZones.contains(d['zoneId']?.toString())).toList();
}
Map<String, dynamic> _metrics(Map<String, dynamic>? reading) { final source = reading?['metrics'] is Map ? Map<String, dynamic>.from(reading!['metrics'] as Map) : reading ?? const <String, dynamic>{}; return {'smokePpm': source['smokePpm'] ?? source['smoke_ppm'], 'gasPpm': source['gasPpm'] ?? source['gas_ppm'], 'flameDetected': source['flameDetected'] == true || source['flame_detected'] == true}; }
Color _severityColor(dynamic severity) => severity == 'CRITICAL' ? AppColors.danger : severity == 'WARNING' ? AppColors.warning : AppColors.muted;
DateTime _date(dynamic value) => DateTime.tryParse(value?.toString() ?? '') ?? DateTime.fromMillisecondsSinceEpoch(0);
String _dateLabel(dynamic value) { if (value == null) return 'Time unavailable'; final d = _date(value).toLocal(); if (d.millisecondsSinceEpoch == 0) return 'Time unavailable'; final y = d.year.toString().padLeft(4, '0'), m = d.month.toString().padLeft(2, '0'), day = d.day.toString().padLeft(2, '0'); final h = d.hour.toString().padLeft(2, '0'), min = d.minute.toString().padLeft(2, '0'), sec = d.second.toString().padLeft(2, '0'); return '$y-$m-$day $h:$min:$sec'; }
String _hazardLabel(dynamic type) { final s = (type ?? 'Hazard event').toString().replaceAll('_', ' ').trim().toLowerCase(); return s.isEmpty ? s : '${s[0].toUpperCase()}${s.substring(1)}'; }
String _triggerText(String type, dynamic value) { final prefix = type.contains('GAS') ? 'LPG' : type.contains('SMOKE') ? 'Smoke' : 'Reading'; return '$prefix: ${value ?? '—'} ppm'; }
Color _levelColor(dynamic value, double threshold, double warning) { final n = value is num ? value.toDouble() : null; return n == null ? AppColors.muted : n >= threshold ? AppColors.danger : n >= warning ? AppColors.warning : AppColors.primary; }
String _propertyName(List<Map<String, dynamic>> properties, Map<String, dynamic> item) => properties.where((p) => p['id']?.toString() == item['propertyId']?.toString()).firstOrNull?['name']?.toString() ?? 'Property';