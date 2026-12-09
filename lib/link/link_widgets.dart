/// Settings of the Mapsoly Link accessories: add (find, pair), see how they
/// are, remove.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../map/ui_kit.dart';
import '../obd/android_rfcomm_transport.dart' show BluetoothPermissionDenied;
import '../settings.dart';
import 'link_ble.dart';
import 'link_service.dart';
import 'link_session.dart';
import 'link_transport.dart';

/// One line about the devices for the settings list.
String linkSummary(AppSettings settings, LinkService service) {
  final devices = settings.link.devices;
  if (devices.isEmpty) return 'Mapsoly Mini и другие';
  final on = service.sessions.values
      .where((s) => s.state == LinkState.connected)
      .length;
  if (devices.length == 1) {
    return on == 1 ? 'На связи' : 'Не на связи';
  }
  return 'На связи $on из ${devices.length}';
}

String _decimal(double v) => v.toStringAsFixed(1).replaceAll('.', ',');

String _networks(int n) {
  final d = n % 10, h = n % 100;
  if (d == 1 && h != 11) return '$n сеть';
  if (d >= 2 && d <= 4 && (h < 12 || h > 14)) return '$n сети';
  return '$n сетей';
}

/// The state of one device in words.
String linkStatus(LinkSession? s, {required bool wifiOn}) {
  if (s == null) return 'Не запущено';
  switch (s.state) {
    case LinkState.off:
      return 'Выключено';
    case LinkState.connecting:
      return 'Подключение…';
    case LinkState.waiting:
      return s.lastError == null
          ? 'Нет связи, пробую снова'
          : 'Нет связи, пробую снова: ${s.lastError}';
    case LinkState.connected:
      if (s.asleep) return 'Спит: пошевелите, чтобы разбудить';
      final parts = <String>['На связи'];
      final b = s.battery;
      if (b != null) {
        parts.add('батарея ${b.percent}%${b.charging ? ', заряжается' : ''}');
      }
      final every = s.wifiInterval;
      if (wifiOn && s.wifiSweeps > 0 && every != null) {
        final slow = every > const Duration(seconds: 15);
        parts.add(
          slow
              ? 'Wi-Fi: ${_networks(s.wifiLastCount)}, в покое реже'
              : 'Wi-Fi: ${_networks(s.wifiLastCount)} '
                    'раз в ${_decimal(every.inMilliseconds / 1000)} с',
        );
      }
      return parts.join(' · ');
  }
}

class LinkSettingsSection extends StatelessWidget {
  const LinkSettingsSection({
    super.key,
    required this.settings,
    required this.service,
  });

  final AppSettings settings;
  final LinkService service;

  Future<void> _add(BuildContext context) async {
    final picked = await showModalBottomSheet<LinkDeviceConfig>(
      context: context,
      showDragHandle: true,
      useRootNavigator: true,
      useSafeArea: true,
      isScrollControlled: true,
      builder: (context) => const _FindSheet(),
    );
    if (picked == null) return;
    final config = settings.link;
    if (config.devices.any((d) => d.key == picked.key)) return;
    settings.link = config.copyWith(devices: [...config.devices, picked]);
  }

  Future<void> _remove(BuildContext context, LinkDeviceConfig d) async {
    final yes = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Убрать ${d.name.isEmpty ? 'устройство' : d.name}?'),
        content: Text(
          d.kind == LinkKind.ble
              ? 'Связь с ним прекратится, сопряжение будет удалено. '
                    'Чтобы вернуть, найдите и сопрягите его снова.'
              : 'Связь с ним прекратится.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Убрать'),
          ),
        ],
      ),
    );
    if (yes != true) return;
    final config = settings.link;
    settings.link = config.copyWith(
      devices: [
        for (final x in config.devices)
          if (x.key != d.key) x,
      ],
    );
    if (d.kind == LinkKind.ble) {
      try {
        await linkBle()?.forget(d.address);
      } on Object {
        // The bond may stay in the system's list; harmless.
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([settings, service]),
      builder: (context, _) {
        final config = settings.link;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SwitchListTile(
              title: const Text('Wi-Fi с устройств'),
              subtitle: const Text(
                'Mini слушает сети каждые 3 секунды, телефону система '
                'разрешает раз в 15–30. Место без спутников точнее',
              ),
              value: config.wifi,
              onChanged: (v) => settings.link = config.copyWith(wifi: v),
            ),
            const SectionHeader('Устройства'),
            if (config.devices.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: Ui.pad),
                child: Text(
                  'Mapsoly Mini подключается по Bluetooth: включите его, '
                  'нажмите «Добавить» и сравните шесть цифр на обоих экранах.',
                ),
              ),
            for (final d in config.devices)
              BigRow(
                icon: d.kind == LinkKind.ble
                    ? Icons.bluetooth_connected
                    : d.kind == LinkKind.usb
                    ? Icons.usb
                    : Icons.lan_outlined,
                title: _title(d, service.sessions[d.key]),
                subtitle: linkStatus(
                  service.sessions[d.key],
                  wifiOn: config.wifi,
                ),
                trailing: IconButton(
                  tooltip: 'Убрать',
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () => _remove(context, d),
                ),
              ),
            Padding(
              padding: const EdgeInsets.all(Ui.pad),
              child: FilledButton.icon(
                style: Ui.filled,
                onPressed: () => _add(context),
                icon: const Icon(Icons.add),
                label: const Text('Добавить устройство'),
              ),
            ),
          ],
        );
      },
    );
  }

  static String _title(LinkDeviceConfig d, LinkSession? s) {
    final hello = s?.hello;
    if (hello != null && hello.name.isNotEmpty) {
      return hello.firmware.isEmpty
          ? hello.name
          : '${hello.name} ${hello.firmware}';
    }
    return d.name.isEmpty ? d.address : d.name;
  }
}

/// Looks for devices (Bluetooth, and USB on Linux) and pairs the chosen one.
class _FindSheet extends StatefulWidget {
  const _FindSheet();

  @override
  State<_FindSheet> createState() => _FindSheetState();
}

class _FindSheetState extends State<_FindSheet> {
  List<LinkBleDevice>? _ble;
  List<String> _usb = const [];
  Object? _error;
  bool _busy = false;
  String? _pairing;

  @override
  void initState() {
    super.initState();
    unawaited(_scan());
  }

  Future<void> _scan() async {
    setState(() {
      _ble = null;
      _error = null;
    });
    if (Platform.isLinux) {
      final usb = await espressifSerialPorts();
      if (mounted) setState(() => _usb = usb);
    }
    final ble = linkBle();
    if (ble == null) {
      if (mounted) setState(() => _ble = const []);
      return;
    }
    try {
      final found = await ble.scan();
      if (mounted) setState(() => _ble = found);
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _error = e;
          _ble = const [];
        });
      }
    }
  }

  Future<bool> _confirm(int code) async {
    if (!mounted) return false;
    final s = code.toString().padLeft(6, '0');
    final yes = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: const Text('Сравните код'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '${s.substring(0, 3)} ${s.substring(3)}',
              style: Theme.of(context).textTheme.displaySmall,
            ),
            const SizedBox(height: Ui.pad),
            const Text(
              'Если на устройстве те же цифры, нажмите «Совпадает» здесь '
              'и кнопку на устройстве.',
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Не совпадает'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Совпадает'),
          ),
        ],
      ),
    );
    return yes == true;
  }

  Future<void> _pick(LinkBleDevice d) async {
    final ble = linkBle();
    if (ble == null || _busy) return;
    setState(() {
      _busy = true;
      _pairing = d.address;
    });
    var ok = d.paired;
    String? why;
    if (!ok) {
      try {
        ok = await ble.pair(d.address, _confirm);
        if (!ok) why = 'Сопряжение не состоялось';
      } on Object catch (e) {
        why = 'Сопряжение не удалось: $e';
      }
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _pairing = null;
    });
    if (!ok) {
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(SnackBar(content: Text(why ?? 'Не удалось')));
      return;
    }
    Navigator.pop(
      context,
      LinkDeviceConfig(kind: LinkKind.ble, address: d.address, name: d.name),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ble = _ble;
    final children = <Widget>[
      ListTile(
        title: Text(
          'Устройства рядом',
          style: Theme.of(context).textTheme.titleMedium,
        ),
        trailing: ble == null
            ? const SizedBox.square(
                dimension: 24,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : IconButton(
                tooltip: 'Искать снова',
                icon: const Icon(Icons.refresh),
                onPressed: _busy ? null : _scan,
              ),
      ),
      for (final path in _usb)
        ListTile(
          minTileHeight: 64,
          leading: const Icon(Icons.usb),
          title: const Text('Mapsoly Mini по проводу'),
          subtitle: Text(path),
          onTap: () => Navigator.pop(
            context,
            LinkDeviceConfig(
              kind: LinkKind.usb,
              address: path,
              name: 'Mapsoly Mini',
            ),
          ),
        ),
      if (_error is BluetoothPermissionDenied)
        const ListTile(
          minTileHeight: 72,
          leading: Icon(Icons.bluetooth_disabled),
          title: Text('Нет доступа к Bluetooth'),
          subtitle: Text(
            'Разрешите приложению «Устройства поблизости» в настройках системы',
          ),
        )
      else if (_error != null)
        ListTile(
          minTileHeight: 72,
          leading: const Icon(Icons.bluetooth_disabled),
          title: const Text('Bluetooth недоступен'),
          subtitle: Text('Включите его. ($_error)'),
        ),
      if (ble != null)
        for (final d in ble)
          ListTile(
            minTileHeight: 64,
            leading: const Icon(Icons.bluetooth),
            title: Text(d.name),
            subtitle: Text(
              [
                d.paired ? 'сопряжено' : 'нажмите, чтобы сопрячь',
                if (d.rssi != null) '${d.rssi} дБм',
              ].join(' · '),
            ),
            trailing: _pairing == d.address
                ? const SizedBox.square(
                    dimension: 24,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : null,
            onTap: _busy ? null : () => _pick(d),
          ),
      if (ble != null && ble.isEmpty && _usb.isEmpty && _error == null)
        const ListTile(
          minTileHeight: 72,
          leading: Icon(Icons.bluetooth_searching),
          title: Text('Ничего не найдено'),
          subtitle: Text(
            'Mini должен быть включён и не спать: пошевелите его '
            'или нажмите кнопку',
          ),
        ),
      const SizedBox(height: Ui.pad),
    ];
    return ListView(shrinkWrap: true, children: children);
  }
}
