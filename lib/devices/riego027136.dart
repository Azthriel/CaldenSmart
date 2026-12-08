import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:hugeicons/hugeicons.dart';
import 'package:msgpack_dart/msgpack_dart.dart';
import 'package:caldensmart/logger.dart';
import '../aws/dynamo/dynamo.dart';
import '../aws/mqtt/mqtt.dart';
import '../global/manager_screen.dart';
import '../master.dart';

//*- Riego 027136_IOT: configuración -*\\
const String kR136ProductCode = '027136_IOT';

/// Pliego, sección 02: zona → 3 s → bomba al encender; bomba → 3 s → zona al apagar.
const int kR136PumpDelaySeg = 3;

/// TODO(firmware): el pliego se contradice sobre w_status por MQTT (5.2 y 5.3
/// hablan de nivel eléctrico, con zonas invertidas; 5.5 dice 0 = apagado,
/// 1 = encendido para todo). Probar con el equipo y ajustar. Si se pone en
/// true, se invierten SOLO las zonas (índices 0–9), tanto al mandar como al
/// leer la telemetría. Mantener igual que RIEGO_027136_ZONAS_INVERTIDAS de la
/// Lambda de Riego.
const bool kR136MqttZonasInvertidas = false;

/// Por BLE el equipo acepta 1/0. Por MQTT el pliego muestra números; si el
/// firmware espera booleanos, poner false.
const bool kR136MqttValorEntero = true;

/// Índices del pliego: 0–9 = Zonas 1–10, 10 = Piscina, 11 = Bomba.
const List<String> r136OutputKeys = [
  'zone1',
  'zone2',
  'zone3',
  'zone4',
  'zone5',
  'zone6',
  'zone7',
  'zone8',
  'zone9',
  'zone10',
  'pool',
  'pump',
];
const int r136PoolIndex = 10;
const int r136PumpIndex = 11;
//*- Riego 027136_IOT: configuración -*\\

//*- Riego 027136_IOT: estado leído por BLE -*\\
Map<String, bool> r136Outputs = {for (final k in r136OutputKeys) k: false};
int r136ZonesEnabled = 10;
bool r136Alerta = false;

/// Formato de IODEVICE detectado en la primera lectura (igual que en Fábrica):
/// false = MessagePack {"zone1": 1, ...}; true = texto "a/b/c" y "índice#estado".
bool r136IoLegacy = false;
List<Map<String, dynamic>> r136Routines = [];
//*- Riego 027136_IOT: estado leído por BLE -*\\

//*- Riego 027136_IOT: helpers -*\\
int r136Index(String key) => r136OutputKeys.indexOf(key);

bool r136IsRiegoOutput(String key) => key != 'pump';

/// Zonas 1..zones_enabled y la piscina. La bomba no se controla desde la
/// pantalla de usuario (solo el instalador).
List<String> r136VisibleOutputs(int zonesEnabled) => [
      for (int z = 1; z <= zonesEnabled.clamp(1, 10); z++) 'zone$z',
      'pool',
    ];

String r136DefaultLabel(String key) {
  if (key == 'pool') return 'Piscina';
  if (key == 'pump') return 'Bomba';
  return 'Zona ${key.replaceAll('zone', '')}';
}

String r136Label(String deviceName, String key) =>
    nicknamesMap['${deviceName}_${r136Index(key)}'] ?? r136DefaultLabel(key);

bool _r136ToBool(dynamic v) => v == true || v == 1 || v == '1' || v == 'true';

/// Valor de w_status a mandar por MQTT para encender/apagar la salida [index].
dynamic r136MqttValue(int index, bool on) {
  bool level = on;
  if (kR136MqttZonasInvertidas && index >= 0 && index <= 9) level = !on;
  return kR136MqttValorEntero ? (level ? 1 : 0) : level;
}

/// Estado funcional (true = encendida) a partir del w_status recibido.
/// Un booleano se toma como ya funcional (lo publican la app y la Lambda);
/// un número es el valor del firmware y se le aplica la inversión si corresponde.
bool r136MqttToBool(int index, dynamic w) {
  if (w is bool) return w;
  final level = _r136ToBool(w);
  if (kR136MqttZonasInvertidas && index >= 0 && index <= 9) return !level;
  return level;
}

/// Llamado desde mqtt.dart antes de procesar un mensaje de devices_tx del
/// 027136: deja w_status como bool funcional, así el resto de la app lo lee
/// igual que en los otros multi-salida.
void r136NormalizeTelemetry(Map<String, dynamic> message) {
  if (!message.containsKey('index')) return;
  final index = int.tryParse(message['index'].toString()) ?? -1;
  message['index'] = index;
  message['w_status'] = r136MqttToBool(index, message['w_status']);
}

/// Lee el estado de las salidas desde globalDATA (lo que llega por MQTT).
Map<String, bool> r136OutputsFromData(Map<String, dynamic> deviceDATA) {
  final out = {for (final k in r136OutputKeys) k: false};
  for (int i = 0; i < r136OutputKeys.length; i++) {
    final raw = deviceDATA['io$i'];
    if (raw == null) continue;
    try {
      final map = raw is String ? jsonDecode(raw) : raw;
      out[r136OutputKeys[i]] = r136MqttToBool(i, map['w_status']);
    } catch (_) {}
  }
  return out;
}

int r136ZonesFromData(Map<String, dynamic> deviceDATA) {
  final v = int.tryParse((deviceDATA['zones_enabled'] ?? '').toString());
  return (v == null || v < 1) ? 10 : v.clamp(1, 10);
}

/// Copia el estado de una salida en globalDATA (y en el provider si hay ref),
/// para que el home y los widgets muestren lo mismo que la pantalla del equipo.
void r136MirrorOutput(String pc, String sn, String key, bool on,
    {WidgetRef? ref}) {
  final i = r136Index(key);
  if (i < 0) return;
  final encoded = {
    'io$i': jsonEncode({'index': i, 'w_status': on})
  };
  globalDATA.putIfAbsent('$pc/$sn', () => {}).addAll(encoded);
  ref?.read(globalDataProvider.notifier).updateData('$pc/$sn', encoded);
}
//*- Riego 027136_IOT: helpers -*\\

//*- Riego 027136_IOT: BLE -*\\
Map<String, dynamic> _r136DecodeMap(List<int> data) {
  final decoded = deserialize(Uint8List.fromList(data));
  return Map<String, dynamic>.from(decoded as Map);
}

bool _r136IsMsgPackMap(List<int> data) =>
    data.isNotEmpty &&
    ((data[0] >= 0x80 && data[0] <= 0x8F) ||
        data[0] == 0xDE ||
        data[0] == 0xDF);

void r136ProcessIO(List<int> data) {
  if (data.isEmpty) return;
  ioValues = data;
  if (_r136IsMsgPackMap(data)) {
    r136IoLegacy = false;
    try {
      final map = _r136DecodeMap(data);
      printLog.i('IO 027136 (msgpack): $map');
      for (final key in r136OutputKeys) {
        if (map.containsKey(key)) r136Outputs[key] = _r136ToBool(map[key]);
      }
    } catch (e) {
      printLog.e('Error decodificando IODEVICE 027136: $e');
    }
    return;
  }

  r136IoLegacy = true;
  try {
    var fun = utf8.decode(data, allowMalformed: true);
    fun = fun.replaceAll(RegExp(r'[^\x20-\x7E]'), '');
    final parts = fun.split('/');
    printLog.i('IO 027136 (texto): $parts');
    for (int i = 0; i < parts.length && i < r136OutputKeys.length; i++) {
      final campos = parts[i].split(':');
      final estado = campos.length >= 2 ? campos[1] : campos[0];
      r136Outputs[r136OutputKeys[i]] = estado.trim() == '1';
    }
  } catch (e) {
    printLog.e('Error procesando IODEVICE 027136 (texto): $e');
  }
}

/// vars: 0:aws:burn:zonas:alerta:... (el firmware actual manda 7 campos).
void r136ProcessVars(List<int> data) {
  try {
    varsValues = data;
    var fun = utf8.decode(data, allowMalformed: true);
    fun = fun.replaceAll(RegExp(r'[^\x20-\x7E]'), '');
    final parts = fun.split(':');
    printLog.i('Vars 027136: $parts');
    if (parts.length > 3) {
      r136ZonesEnabled =
          (int.tryParse(parts[3].trim()) ?? r136ZonesEnabled).clamp(1, 10);
    }
    if (parts.length > 4) r136Alerta = parts[4].trim() == '1';
  } catch (e) {
    printLog.e('Error procesando vars 027136: $e');
  }
}

void r136ProcessRoutines(List<int> data) {
  if (data.isEmpty) return;
  try {
    final map = _r136DecodeMap(data);
    printLog.i('Rutinas 027136: $map');
    final list = <Map<String, dynamic>>[];
    for (final entry in map.entries) {
      if (entry.value is Map) {
        list.add(Map<String, dynamic>.from(entry.value as Map));
      }
    }
    list.sort((a, b) => (int.tryParse('${a['id']}') ?? 0)
        .compareTo(int.tryParse('${b['id']}') ?? 0));
    r136Routines = list;
  } catch (e) {
    printLog.e('Error decodificando rutinas 027136: $e');
  }
}

/// Lecturas BLE de la precarga. Cada una es tolerante a fallos.
Future<void> r136Precharge(String pc, String sn) async {
  final bm = BluetoothManager();
  r136Outputs = {for (final k in r136OutputKeys) k: false};
  r136IoLegacy = false;
  r136Routines = [];
  try {
    r136ProcessIO(await bm.ioUuid.read());
  } catch (e) {
    printLog.e('Error leyendo IODEVICE 027136: $e');
  }
  try {
    r136ProcessVars(await bm.varsUuid.read());
  } catch (e) {
    printLog.e('Error leyendo vars 027136: $e');
  }
  try {
    r136ProcessRoutines(await bm.routineUuid.read());
  } catch (e) {
    printLog.e('Error leyendo rutinas 027136: $e');
  }

  for (final key in r136OutputKeys) {
    r136MirrorOutput(pc, sn, key, r136Outputs[key] ?? false);
  }
  globalDATA.putIfAbsent('$pc/$sn', () => {}).addAll({
    'zones_enabled': r136ZonesEnabled,
    'alerta': r136Alerta ? 1 : 0,
  });
}

/// Escribe en IODEVICE. 1 = enciende, 0 = apaga.
Future<void> r136WriteBle(Map<String, bool> outputs) async {
  final bm = BluetoothManager();
  if (r136IoLegacy) {
    for (final e in outputs.entries) {
      final index = r136Index(e.key);
      if (index < 0) continue;
      final msg = '$index#${e.value ? '1' : '0'}';
      printLog.i('IO 027136 (texto) -> $msg');
      await bm.ioUuid.write(msg.codeUnits);
    }
    return;
  }
  final payload = {for (final e in outputs.entries) e.key: e.value ? 1 : 0};
  printLog.i('IO 027136 (msgpack) -> $payload');
  await bm.ioUuid.write(serialize(payload));
}

/// Manda por MQTT {"w_status": v, "index": n} SIN retain: un comando retenido
/// (por ejemplo "bomba ON") se volvería a aplicar cuando el equipo se reconecte.
Future<void> r136WriteMqtt(String deviceName, Map<String, bool> outputs) async {
  final pc = DeviceManager.getProductCode(deviceName);
  final sn = DeviceManager.extractSerialNumber(deviceName);
  for (final e in outputs.entries) {
    final index = r136Index(e.key);
    if (index < 0) continue;
    final msg =
        jsonEncode({'w_status': r136MqttValue(index, e.value), 'index': index});
    await sendMessagemqtt('devices_rx/$pc/$sn', msg, retain: false);
  }
}
//*- Riego 027136_IOT: BLE -*\\

//*- Riego 027136_IOT: secuencias (exclusividad + bomba) -*\\
/// El pliego deja la exclusividad y el retardo de bomba a cargo del control:
/// el firmware no los garantiza. Esta clase los aplica tanto por BLE (pantalla
/// del equipo) como por MQTT (tarjeta del home).
class R136Sequencer {
  static final Set<String> _busy = {};

  static bool isBusy(String deviceName) => _busy.contains(deviceName);

  static Future<void> _send(
          String deviceName, Map<String, bool> outputs, bool ble) =>
      ble ? r136WriteBle(outputs) : r136WriteMqtt(deviceName, outputs);

  /// Enciende [key] (zona o piscina): apaga la salida activa si había otra,
  /// enciende la nueva y 3 s después la bomba.
  /// Devuelve null si salió bien, o el mensaje de error.
  static Future<String?> activar(
    String deviceName,
    String key, {
    required Map<String, bool> estado,
    required bool ble,
    void Function(String paso)? onPaso,
    void Function(String key, bool on)? onEstado,
  }) async {
    if (isBusy(deviceName)) return 'Hay una acción en curso, esperá un momento';
    if (!await checkAdminTimePermission(deviceName)) {
      return 'No tienes permisos para realizar esta acción en este momento';
    }
    _busy.add(deviceName);
    try {
      final otras = estado.entries
          .where((e) => r136IsRiegoOutput(e.key) && e.key != key && e.value)
          .map((e) => e.key)
          .toList();

      if (otras.isNotEmpty) {
        if (estado['pump'] ?? false) {
          onPaso?.call('Apagando la bomba...');
          await _send(deviceName, {'pump': false}, ble);
          onEstado?.call('pump', false);
          await Future.delayed(const Duration(seconds: kR136PumpDelaySeg));
        }
        for (final o in otras) {
          onPaso?.call('Apagando ${r136Label(deviceName, o)}...');
          await _send(deviceName, {o: false}, ble);
          onEstado?.call(o, false);
        }
      }

      onPaso?.call('Encendiendo ${r136Label(deviceName, key)}...');
      await _send(deviceName, {key: true}, ble);
      onEstado?.call(key, true);

      onPaso?.call('La bomba se enciende en $kR136PumpDelaySeg s...');
      await Future.delayed(const Duration(seconds: kR136PumpDelaySeg));
      await _send(deviceName, {'pump': true}, ble);
      onEstado?.call('pump', true);

      await registerAdminUsage(
          deviceName, 'Encendió ${r136Label(deviceName, key)}');
      return null;
    } catch (e) {
      printLog.e('Error encendiendo $key en $deviceName: $e');
      return 'No se pudo completar la acción';
    } finally {
      _busy.remove(deviceName);
    }
  }

  /// Apaga [key]: primero la bomba, 3 s y después la salida.
  static Future<String?> desactivar(
    String deviceName,
    String key, {
    required Map<String, bool> estado,
    required bool ble,
    void Function(String paso)? onPaso,
    void Function(String key, bool on)? onEstado,
  }) async {
    if (isBusy(deviceName)) return 'Hay una acción en curso, esperá un momento';
    if (!await checkAdminTimePermission(deviceName)) {
      return 'No tienes permisos para realizar esta acción en este momento';
    }
    _busy.add(deviceName);
    try {
      if (estado['pump'] ?? false) {
        onPaso?.call('Apagando la bomba...');
        await _send(deviceName, {'pump': false}, ble);
        onEstado?.call('pump', false);
        onPaso?.call(
            '${r136Label(deviceName, key)} se apaga en $kR136PumpDelaySeg s...');
        await Future.delayed(const Duration(seconds: kR136PumpDelaySeg));
      }
      onPaso?.call('Apagando ${r136Label(deviceName, key)}...');
      await _send(deviceName, {key: false}, ble);
      onEstado?.call(key, false);

      await registerAdminUsage(
          deviceName, 'Apagó ${r136Label(deviceName, key)}');
      return null;
    } catch (e) {
      printLog.e('Error apagando $key en $deviceName: $e');
      return 'No se pudo completar la acción';
    } finally {
      _busy.remove(deviceName);
    }
  }
}
//*- Riego 027136_IOT: secuencias (exclusividad + bomba) -*\\

//*- Riego 027136_IOT: pantalla del equipo -*\\
class Riego027136Page extends ConsumerStatefulWidget {
  const Riego027136Page({super.key});
  @override
  Riego027136PageState createState() => Riego027136PageState();
}

class Riego027136PageState extends ConsumerState<Riego027136Page> {
  final String pc = DeviceManager.getProductCode(deviceName);
  final String sn = DeviceManager.extractSerialNumber(deviceName);
  final PageController _pageController = PageController(initialPage: 0);
  final List<StreamSubscription> _subs = [];
  int _selectedIndex = 0;
  bool _isAnimating = false;
  String _paso = '';

  @override
  void initState() {
    super.initState();
    nickname = nicknamesMap[deviceName] ?? deviceName;

    if (deviceOwner) {
      if (vencimientoAdmSec < 10 && vencimientoAdmSec > 0) {
        showPaymentText(true, vencimientoAdmSec, navigatorKey.currentContext!);
      }
      if (vencimientoAT < 10 && vencimientoAT > 0) {
        showPaymentText(false, vencimientoAT, navigatorKey.currentContext!);
      }
    }

    WidgetsBinding.instance.addPostFrameCallback((_) async {
      updateWifiValues(toolsValues);
      if (shouldUpdateDevice) {
        await showUpdateDialog(context);
      }
    });
    subscribeToWifiStatus();
    subToIO();

    if (bluetoothManager.hasLoggerBle) getRecordedData(deviceName);
    registerLoggerSubscription != null
        ? bluetoothManager.device
            .cancelWhenDisconnected(registerLoggerSubscription!)
        : null;
  }

  @override
  void dispose() {
    for (final s in _subs) {
      s.cancel();
    }
    _pageController.dispose();
    super.dispose();
  }

  void _safeSetState(VoidCallback fn) {
    if (mounted) setState(fn);
  }

  //*- BLE -*\\
  void updateWifiValues(List<int> data) {
    var fun = utf8.decode(data);
    fun = fun.replaceAll(RegExp(r'[^\x20-\x7E]'), '');
    var parts = fun.split(':');
    final match = RegExp(r'\((\d+)\)').firstMatch(parts.length > 2 ? parts[2] : '');
    if (match != null) {
      int users = int.parse(match.group(1).toString());
      userConnected = users > 1;
    }

    final wifiNotifier = ref.read(wifiProvider.notifier);

    if (parts[0] == 'WCS_CONNECTED') {
      atemp = false;
      nameOfWifi = parts.length > 1 ? parts[1] : '';
      isWifiConnected = true;
      errorMessage = '';
      errorSintax = '';
      werror = false;
      signalPower =
          parts.length > 3 ? (int.tryParse(parts[3]) ?? -30) : -30;
      wifiNotifier.updateStatus(
          'CONECTADO', Colors.green, wifiPower(signalPower));
    } else if (parts[0] == 'WCS_DISCONNECTED') {
      isWifiConnected = false;
      nameOfWifi = '';
      wifiNotifier.updateStatus(
          'DESCONECTADO', Colors.red, HugeIcons.strokeRoundedWifiOff02);

      if (atemp && parts.length > 1) {
        _safeSetState(() {
          wifiNotifier.updateStatus(
              'DESCONECTADO', Colors.red, HugeIcons.strokeRoundedAlert02);
          werror = true;
          if (parts[1] == '202' || parts[1] == '15') {
            errorMessage = 'Contraseña incorrecta';
          } else if (parts[1] == '201') {
            errorMessage = 'La red especificada no existe';
          } else if (parts[1] == '1') {
            errorMessage = 'Error desconocido';
          } else {
            errorMessage = parts[1];
          }
          final code = int.tryParse(parts[1]);
          if (code != null) errorSintax = getWifiErrorSintax(code);
        });
      }
    }
    _safeSetState(() {});
  }

  void subscribeToWifiStatus() async {
    try {
      await bluetoothManager.toolsUuid.setNotifyValue(true);
      final wifiSub = bluetoothManager.toolsUuid.onValueReceived
          .listen((List<int> status) => updateWifiValues(status));
      _subs.add(wifiSub);
      bluetoothManager.device.cancelWhenDisconnected(wifiSub);
    } catch (e) {
      printLog.e('Error suscribiendo a TOOLS 027136: $e');
    }
  }

  void subToIO() async {
    try {
      await bluetoothManager.ioUuid.setNotifyValue(true);
      final ioSub = bluetoothManager.ioUuid.onValueReceived.listen((data) {
        r136ProcessIO(data);
        for (final key in r136OutputKeys) {
          r136MirrorOutput(pc, sn, key, r136Outputs[key] ?? false, ref: ref);
        }
        _safeSetState(() {});
      });
      _subs.add(ioSub);
      bluetoothManager.device.cancelWhenDisconnected(ioSub);
    } catch (e) {
      printLog.e('Error suscribiendo a IODEVICE 027136: $e');
    }
  }

  //*- Acciones -*\\
  Future<void> _toggle(String key) async {
    if (R136Sequencer.isBusy(deviceName)) return;
    final bool on = r136Outputs[key] ?? false;
    final estado = Map<String, bool>.from(r136Outputs);

    void onPaso(String p) => _safeSetState(() => _paso = p);
    void onEstado(String k, bool v) {
      r136Outputs[k] = v;
      r136MirrorOutput(pc, sn, k, v, ref: ref);
      _safeSetState(() {});
    }

    final error = on
        ? await R136Sequencer.desactivar(deviceName, key,
            estado: estado, ble: true, onPaso: onPaso, onEstado: onEstado)
        : await R136Sequencer.activar(deviceName, key,
            estado: estado, ble: true, onPaso: onPaso, onEstado: onEstado);

    _safeSetState(() => _paso = '');
    if (error != null) showToast(error);
  }

  void _editOutputName(String key) {
    final i = r136Index(key);
    final controller =
        TextEditingController(text: r136Label(deviceName, key));
    showAlertDialog(
      context,
      false,
      Text('Editar nombre', style: GoogleFonts.poppins(color: color0)),
      TextField(
        controller: controller,
        style: const TextStyle(color: color0),
        cursorColor: color0,
        decoration: InputDecoration(
          hintText: 'Nuevo nombre para ${r136DefaultLabel(key)}',
          hintStyle: TextStyle(color: color0.withValues(alpha: 0.6)),
          enabledBorder: UnderlineInputBorder(
            borderSide: BorderSide(color: color0.withValues(alpha: 0.5)),
          ),
          focusedBorder: const UnderlineInputBorder(
            borderSide: BorderSide(color: color0),
          ),
        ),
      ),
      <Widget>[
        TextButton(
          style: ButtonStyle(foregroundColor: WidgetStateProperty.all(color0)),
          child: const Text('Cancelar'),
          onPressed: () => Navigator.of(context).pop(),
        ),
        TextButton(
          style: ButtonStyle(foregroundColor: WidgetStateProperty.all(color0)),
          child: const Text('Guardar'),
          onPressed: () {
            setState(() {
              nicknamesMap['${deviceName}_$i'] = controller.text.trim();
              putNicknames(currentUserEmail, nicknamesMap);
            });
            Navigator.of(context).pop();
          },
        ),
      ],
    );
  }

  //*- Navegación -*\\
  void onItemChanged(int index) {
    if (!_isAnimating) {
      setState(() {
        _isAnimating = true;
        _selectedIndex = index;
      });
      Future.delayed(const Duration(milliseconds: 300), () {
        if (mounted) setState(() => _isAnimating = false);
      });
    }
  }

  void onItemTapped(int index) {
    if (_selectedIndex != index && !_isAnimating) {
      setState(() => _isAnimating = true);
      _pageController
          .animateToPage(index,
              duration: const Duration(milliseconds: 600),
              curve: Curves.easeInOut)
          .then((_) {
        if (mounted) {
          setState(() {
            _selectedIndex = index;
            _isAnimating = false;
          });
        }
      });
    }
  }

  void _disconnect() {
    showDisconnectDialog(context);
    Future.delayed(const Duration(seconds: 2), () async {
      await bluetoothManager.device.disconnect();
      if (mounted) {
        Navigator.pop(context);
        Navigator.pushReplacementNamed(context, '/menu');
      }
    });
  }

  //*- Visual -*\\
  Widget _outputTile(String key) {
    final bool on = r136Outputs[key] ?? false;
    final bool busy = R136Sequencer.isBusy(deviceName);
    final bool isPool = key == 'pool';
    return GestureDetector(
      onTap: busy ? null : () => _toggle(key),
      onLongPress: () => _editOutputName(key),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 300),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: color1,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: on ? Colors.lightBlueAccent : Colors.transparent,
            width: 3,
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.1),
              blurRadius: 8,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              isPool ? Icons.pool : Icons.water_drop,
              size: 38,
              color: on ? Colors.lightBlueAccent : color0.withValues(alpha: 0.6),
            ),
            const SizedBox(height: 8),
            Text(
              r136Label(deviceName, key),
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: GoogleFonts.poppins(
                color: color0,
                fontSize: 16,
                fontWeight: FontWeight.bold,
              ),
            ),
            Text(
              on ? (isPool ? 'Encendida' : 'Regando') : 'Apagada',
              style: GoogleFonts.poppins(
                color: on ? Colors.lightBlueAccent : color0.withValues(alpha: 0.6),
                fontSize: 14,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _controlPage() {
    final visibles = r136VisibleOutputs(r136ZonesEnabled);
    final bool pumpOn = r136Outputs['pump'] ?? false;
    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (r136Alerta)
            Container(
              margin: const EdgeInsets.only(bottom: 12),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: color3.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: color3),
              ),
              child: Row(
                children: [
                  const Icon(HugeIcons.strokeRoundedAlert02, color: color3),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'Alerta de alimentación en el equipo',
                      style: GoogleFonts.poppins(
                          color: color3, fontWeight: FontWeight.bold),
                    ),
                  ),
                ],
              ),
            ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            decoration: BoxDecoration(
              color: color1,
              borderRadius: BorderRadius.circular(15),
            ),
            child: Row(
              children: [
                Icon(Icons.settings_input_component,
                    color: pumpOn ? Colors.lightBlueAccent : color0),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Bomba: ${pumpOn ? 'encendida' : 'apagada'}',
                    style: GoogleFonts.poppins(color: color0, fontSize: 16),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            height: 24,
            child: Text(
              _paso,
              textAlign: TextAlign.center,
              style: GoogleFonts.poppins(color: color1, fontSize: 14),
            ),
          ),
          GridView.count(
            crossAxisCount: 2,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            mainAxisSpacing: 14,
            crossAxisSpacing: 14,
            childAspectRatio: 1.15,
            children: [for (final key in visibles) _outputTile(key)],
          ),
          const SizedBox(height: 14),
          Text(
            'Solo una zona o la piscina puede estar activa a la vez. '
            'Mantené presionada una salida para cambiarle el nombre.',
            textAlign: TextAlign.center,
            style: GoogleFonts.poppins(
                color: color1.withValues(alpha: 0.6), fontSize: 13),
          ),
          SizedBox(height: bottomBarHeight + 40),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final TextStyle poppinsStyle = GoogleFonts.poppins();
    final wifiState = ref.watch(wifiProvider);
    final bool isRegularUser = !deviceOwner && !secondaryAdmin;

    if (!canUseDevice) return const NotAllowedScreen();
    if (userConnected && lastUser > 1) return const DeviceInUseScreen();
    if (isRegularUser && owner != '' && !tenant) {
      return const AccessDeniedScreen();
    }
    if (specialUser && !labProcessFinished) {
      return const LabProcessNotFinished();
    }

    final List<Widget> pages = [
      _controlPage(),
      ManagerScreen(deviceName: deviceName),
    ];

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) => _disconnect(),
      child: Scaffold(
        appBar: AppBar(
          backgroundColor: color1,
          title: GestureDetector(
            onTap: () {
              final controller = TextEditingController(text: nickname);
              showAlertDialog(
                context,
                avoidKeyboard: true,
                false,
                const Text('Editar identificación del dispositivo',
                    style: TextStyle(color: color0)),
                TextField(
                  style: const TextStyle(color: color0),
                  cursorColor: const Color(0xFFFFFFFF),
                  controller: controller,
                  decoration: const InputDecoration(
                    hintText:
                        'Introduce tu nueva identificación del dispositivo',
                    hintStyle: TextStyle(color: color0),
                    enabledBorder: UnderlineInputBorder(
                        borderSide: BorderSide(color: color0)),
                    focusedBorder: UnderlineInputBorder(
                        borderSide: BorderSide(color: color0)),
                  ),
                ),
                <Widget>[
                  TextButton(
                    style: ButtonStyle(
                        foregroundColor: WidgetStateProperty.all(color0)),
                    child: const Text('Cancelar'),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                  TextButton(
                    style: ButtonStyle(
                        foregroundColor: WidgetStateProperty.all(color0)),
                    child: const Text('Guardar'),
                    onPressed: () {
                      setState(() {
                        nickname = controller.text;
                        nicknamesMap[deviceName] = controller.text;
                        putNicknames(currentUserEmail, nicknamesMap);
                      });
                      Navigator.of(context).pop();
                    },
                  ),
                ],
              );
            },
            child: Row(
              children: [
                Expanded(
                  child: SizedBox(
                    height: 30,
                    width: 2,
                    child: AutoScrollingText(
                      text: nickname,
                      style: poppinsStyle.copyWith(color: color0),
                      velocity: 50,
                    ),
                  ),
                ),
                const SizedBox(width: 3),
                const Icon(HugeIcons.strokeRoundedPen01,
                    size: 20, color: color0),
              ],
            ),
          ),
          leading: IconButton(
            icon: const Icon(HugeIcons.strokeRoundedArrowLeft02),
            color: color0,
            onPressed: _disconnect,
          ),
          actions: [
            globalDATA['$pc/$sn']?['cstate'] ?? false
                ? const ImageIcon(AssetImage(CaldenIcons.cloud),
                    size: 35, color: color0)
                : const ImageIcon(AssetImage(CaldenIcons.cloudOff),
                    size: 25, color: color0),
            IconButton(
              icon: wifiState.wifiIcon is String
                  ? ImageIcon(AssetImage(wifiState.wifiIcon),
                      color: color0, size: 24)
                  : Icon(wifiState.wifiIcon, color: color0, size: 24),
              onPressed: () => wifiText(context),
            ),
          ],
        ),
        backgroundColor: color0,
        resizeToAvoidBottomInset: false,
        body: Stack(
          children: [
            PageView(
              controller: _pageController,
              physics: _isAnimating
                  ? const NeverScrollableScrollPhysics()
                  : const BouncingScrollPhysics(),
              onPageChanged: onItemChanged,
              children: pages,
            ),
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: SafeArea(
                child: CurvedNavigationBar(
                  index: _selectedIndex,
                  height: 75.0,
                  items: const <Widget>[
                    Icon(HugeIcons.strokeRoundedHome11,
                        size: 30, color: color0),
                    Icon(HugeIcons.strokeRoundedSettings02,
                        size: 30, color: color0),
                  ],
                  color: color1,
                  buttonBackgroundColor: color1,
                  backgroundColor: Colors.transparent,
                  animationCurve: Curves.easeInOut,
                  animationDuration: const Duration(milliseconds: 600),
                  onTap: onItemTapped,
                  letIndexChange: (index) => true,
                ),
              ),
            ),
            Positioned(
              bottom: 0,
              left: 0,
              right: 0,
              child: Container(
                height: MediaQuery.of(context).padding.bottom,
                color: Colors.black,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
//*- Riego 027136_IOT: pantalla del equipo -*\\

//*- Riego 027136_IOT: tarjeta del home (control por MQTT) -*\\
class R136HomeCard extends ConsumerStatefulWidget {
  final String deviceName;
  final int index;
  final Map<String, dynamic> deviceDATA;
  final bool online;
  final bool owner;
  final bool isRestrictedAdmin;
  final bool networkUnstable;
  final Color cardColor;
  final EdgeInsets cardMargin;
  final double cardElevation;
  final ShapeBorder cardShape;
  final Widget notOwnerWarning;
  final VoidCallback onDelete;

  const R136HomeCard({
    super.key,
    required this.deviceName,
    required this.index,
    required this.deviceDATA,
    required this.online,
    required this.owner,
    required this.isRestrictedAdmin,
    required this.networkUnstable,
    required this.cardColor,
    required this.cardMargin,
    required this.cardElevation,
    required this.cardShape,
    required this.notOwnerWarning,
    required this.onDelete,
  });

  @override
  R136HomeCardState createState() => R136HomeCardState();
}

class R136HomeCardState extends ConsumerState<R136HomeCard> {
  String _paso = '';

  String get _pc => DeviceManager.getProductCode(widget.deviceName);
  String get _sn => DeviceManager.extractSerialNumber(widget.deviceName);

  Future<void> _toggle(String key, bool on) async {
    final estado = r136OutputsFromData(widget.deviceDATA);
    void onPaso(String p) {
      if (mounted) setState(() => _paso = p);
    }

    void onEstado(String k, bool v) =>
        r136MirrorOutput(_pc, _sn, k, v, ref: ref);

    final error = on
        ? await R136Sequencer.desactivar(widget.deviceName, key,
            estado: estado, ble: false, onPaso: onPaso, onEstado: onEstado)
        : await R136Sequencer.activar(widget.deviceName, key,
            estado: estado, ble: false, onPaso: onPaso, onEstado: onEstado);
    if (mounted) setState(() => _paso = '');
    if (error != null) showToast(error);
  }

  @override
  Widget build(BuildContext context) {
    final estado = r136OutputsFromData(widget.deviceDATA);
    final zones = r136ZonesFromData(widget.deviceDATA);
    final bool alerta = _r136ToBool(widget.deviceDATA['alerta']);
    final bool busy = R136Sequencer.isBusy(widget.deviceName);
    final bool pumpOn = estado['pump'] ?? false;

    return Card(
      color: widget.cardColor,
      margin: widget.cardMargin,
      elevation: widget.cardElevation,
      shape: widget.cardShape,
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          tilePadding: const EdgeInsets.symmetric(horizontal: 16.0),
          iconColor: color4,
          collapsedIconColor: color4,
          title: Row(
            children: [
              ReorderableDragStartListener(
                index: widget.index,
                child: const Icon(HugeIcons.strokeRoundedMenu01,
                    color: Colors.grey),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      nicknamesMap[widget.deviceName] ?? widget.deviceName,
                      style: GoogleFonts.poppins(
                          color: color0, fontWeight: FontWeight.bold),
                      overflow: TextOverflow.ellipsis,
                      maxLines: 1,
                    ),
                    Row(
                      spacing: 10,
                      children: [
                        Text(
                          widget.online ? '● CONECTADO' : '● DESCONECTADO',
                          style: GoogleFonts.poppins(
                            color: widget.online ? Colors.green : color3,
                            fontSize: 15,
                          ),
                        ),
                        widget.online
                            ? const ImageIcon(AssetImage(CaldenIcons.cloud),
                                color: Colors.green, size: 25)
                            : const ImageIcon(AssetImage(CaldenIcons.cloudOff),
                                color: color3, size: 15),
                      ],
                    ),
                    if (widget.online && widget.networkUnstable)
                      Text(
                        '⚠ Red inestable',
                        style: GoogleFonts.poppins(
                            color: Colors.orange, fontSize: 15),
                      ),
                    if (alerta)
                      Text(
                        '⚠ Alerta de alimentación',
                        style:
                            GoogleFonts.poppins(color: color3, fontSize: 15),
                      ),
                  ],
                ),
              ),
            ],
          ),
          children: <Widget>[
            if (widget.isRestrictedAdmin)
              Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 5),
                child: Text(
                  'El dueño del equipo restringió su uso por wifi.',
                  style: GoogleFonts.poppins(color: color3, fontSize: 15),
                ),
              )
            else if (widget.online) ...[
              for (final key in r136VisibleOutputs(zones))
                ListTile(
                  title: Text(
                    r136Label(widget.deviceName, key),
                    style: GoogleFonts.poppins(
                        color: color0, fontWeight: FontWeight.bold),
                  ),
                  subtitle: Text(
                    (estado[key] ?? false)
                        ? (key == 'pool' ? 'Encendida' : 'Regando')
                        : 'Apagada',
                    style: GoogleFonts.poppins(
                      color:
                          (estado[key] ?? false) ? Colors.green : color4,
                      fontSize: 15,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  trailing: widget.owner
                      ? Switch(
                          activeThumbColor: const Color(0xFF9C9D98),
                          activeTrackColor: const Color(0xFFB2B5AE),
                          inactiveThumbColor: const Color(0xFFB2B5AE),
                          inactiveTrackColor: const Color(0xFF9C9D98),
                          value: estado[key] ?? false,
                          onChanged: busy
                              ? null
                              : (_) => _toggle(key, estado[key] ?? false),
                        )
                      : null,
                ),
              ListTile(
                title: Text(
                  'Bomba',
                  style: GoogleFonts.poppins(
                      color: color0, fontWeight: FontWeight.bold),
                ),
                subtitle: Text(
                  pumpOn ? 'Encendida' : 'Apagada',
                  style: GoogleFonts.poppins(
                    color: pumpOn ? Colors.green : color4,
                    fontSize: 15,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              if (_paso.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(
                    _paso,
                    style: GoogleFonts.poppins(color: color0, fontSize: 13),
                  ),
                ),
              if (!widget.owner) widget.notOwnerWarning,
            ],
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(left: 20.0, bottom: 16.0),
                    child: !widget.online
                        ? Text(
                            'El equipo debe estar\nconectado para su uso',
                            style: GoogleFonts.poppins(
                                color: color3, fontSize: 15),
                          )
                        : const SizedBox(height: 0),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(right: 16.0, bottom: 8.0),
                  child: IconButton(
                    icon: const Icon(HugeIcons.strokeRoundedDelete02,
                        color: color0, size: 20),
                    onPressed: widget.onDelete,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
//*- Riego 027136_IOT: tarjeta del home (control por MQTT) -*\\
