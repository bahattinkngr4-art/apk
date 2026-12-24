import 'dart:convert';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

const api = 'https://api.modrinth.com/v2';
const headers = {'User-Agent': 'MachinaLauncher/1.0'};
const folders = {'mod': 'mods', 'resourcepack': 'resourcepacks', 'map': 'maps'};

void main() => runApp(const App());

class App extends StatefulWidget {
  const App({super.key});
  @override
  State<App> createState() => _AppState();
}

class _AppState extends State<App> {
  Map<String, dynamic> cfg = {
    'profiles': [], 'accounts': [], 'account': '', 'ram': 2048.0,
    'dir': '', 'manifest': '', 'blue': false
  };
  SharedPreferences? prefs;
  int tab = 0;
  final messenger = GlobalKey<ScaffoldMessengerState>();
  final navigator = GlobalKey<NavigatorState>();
  final progress = ValueNotifier<double?>(null);
  final query = TextEditingController();
  String type = 'mod';
  String? target;
  List hits = [];
  bool loading = false;
  int searchId = 0;

  @override
  void initState() {
    super.initState();
    init();
  }

  Future<void> init() async {
    prefs = await SharedPreferences.getInstance();
    final saved = prefs!.getString('cfg');
    if (saved != null) cfg.addAll(jsonDecode(saved));
    if (cfg['dir'] == '') {
      cfg['dir'] = (await getExternalStorageDirectory())!.path;
    }
    setState(() {});
  }

  void save() {
    prefs?.setString('cfg', jsonEncode(cfg));
    setState(() {});
  }

  void say(String s) =>
      messenger.currentState?.showSnackBar(SnackBar(content: Text(s)));

  Directory folder(Map p, String kind) =>
      Directory('${cfg['dir']}/profiles/${p['id']}/${folders[kind]}')
        ..createSync(recursive: true);

  Map? get profile {
    final list = cfg['profiles'] as List;
    if (list.isEmpty) return null;
    return list.firstWhere((p) => p['id'] == target, orElse: () => list.first);
  }

  Future<dynamic> getJson(Uri url) async {
    final r = await http.get(url, headers: headers).timeout(const Duration(seconds: 20));
    if (r.statusCode != 200) throw 'HTTP ${r.statusCode}';
    return jsonDecode(utf8.decode(r.bodyBytes));
  }

  Future<void> search() async {
    final id = ++searchId;
    setState(() => loading = true);
    try {
      List result;
      final custom = cfg['manifest'] as String;
      if (custom.isNotEmpty) {
        final all = await getJson(Uri.parse(custom)) as List;
        result = all.where((h) => (h['type'] ?? 'mod') == type &&
            '${h['title']}'.toLowerCase().contains(query.text.toLowerCase())).toList();
      } else if (type == 'map') {
        result = [];
      } else {
        final p = profile;
        final facets = [
          ['project_type:$type'],
          if (p != null) ['versions:${p['mc']}'],
          if (p != null && type == 'mod') ['categories:${p['loader']}'],
        ];
        result = (await getJson(Uri.parse('$api/search').replace(queryParameters: {
          'query': query.text, 'limit': '30', 'facets': jsonEncode(facets)
        })))['hits'];
      }
      if (id == searchId) hits = result;
    } catch (e) {
      say('Arama hatası: $e');
    }
    if (id == searchId && mounted) setState(() => loading = false);
  }

  Future<void> fetch(String url, Directory dir, String name) async {
    final safe = name.split(RegExp(r'[/\\]')).last;
    final file = File('${dir.path}/$safe');
    if (file.existsSync() || File('${file.path}.disabled').existsSync()) return;
    final client = http.Client();
    final part = File('${file.path}.part');
    try {
      final r = await client.send(http.Request('GET', Uri.parse(url))..headers.addAll(headers));
      if (r.statusCode != 200) throw 'HTTP ${r.statusCode}';
      final out = part.openWrite();
      var got = 0;
      try {
        await for (final chunk in r.stream.timeout(const Duration(seconds: 30))) {
          out.add(chunk);
          got += chunk.length;
          if ((r.contentLength ?? 0) > 0) progress.value = got / r.contentLength!;
        }
      } finally {
        await out.close();
      }
      await part.rename(file.path);
    } finally {
      client.close();
      if (part.existsSync()) part.deleteSync();
    }
  }

  Future<void> modrinth(String project, Map p, String kind, Set seen) async {
    if (!seen.add(project)) return;
    final versions = await getJson(Uri.parse('$api/project/$project/version').replace(queryParameters: {
      'game_versions': jsonEncode([p['mc']]),
      if (kind == 'mod') 'loaders': jsonEncode([p['loader']]),
    })) as List;
    if (versions.isEmpty) throw '${p['loader']} ${p['mc']} için uyumlu sürüm yok';
    final v = versions.first;
    final f = (v['files'] as List).firstWhere((f) => f['primary'] == true, orElse: () => v['files'][0]);
    await fetch(f['url'], folder(p, kind), f['filename']);
    for (final d in v['dependencies']) {
      if (d['dependency_type'] == 'required' && d['project_id'] != null) {
        await modrinth(d['project_id'], p, 'mod', seen);
      }
    }
  }

  Future<void> install(Map h) async {
    final p = profile;
    if (p == null) return say('Önce bir profil oluştur.');
    if (progress.value != null) return say('Başka bir indirme sürüyor.');
    final kind = type;
    progress.value = 0;
    try {
      if (h['url'] != null) {
        await fetch(h['url'], folder(p, kind), h['filename'] ?? Uri.parse(h['url']).pathSegments.last);
      } else {
        await modrinth(h['project_id'], p, kind, {});
      }
      say('${h['title']} → ${p['name']} kuruldu');
    } catch (e) {
      say('İndirme hatası: $e');
    }
    progress.value = null;
  }

  Future<void> play(Map p) async {
    final nick = cfg['account'] as String;
    if (nick.isEmpty) {
      setState(() => tab = 2);
      return say('Önce kullanıcı adı ekle.');
    }
    await Clipboard.setData(ClipboardData(text: nick));
    final ok = await const MethodChannel('machina/launch').invokeMethod<bool>('launch', {
      'pkg': p['pkg'], 'username': nick, 'version': p['mc'], 'loader': p['loader'],
      'gameDir': '${cfg['dir']}/profiles/${p['id']}', 'ram': '${(cfg['ram'] as num).round()}',
    });
    say(ok == true ? 'Açılıyor. Kullanıcı adı panoya kopyalandı.' : 'Paket bulunamadı: ${p['pkg']}');
  }

  Future<bool> dialog(String title, List<Widget> children) async =>
      await showDialog<bool>(
          context: navigator.currentContext!,
          builder: (c) => AlertDialog(
                title: Text(title),
                content: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: children)),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Vazgeç')),
                  FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Tamam')),
                ],
              )) ?? false;

  Widget field(TextEditingController c, String label) =>
      TextField(controller: c, decoration: InputDecoration(labelText: label));

  Future<void> newProfile() async {
    final name = TextEditingController(text: 'Modlu Paket 1');
    final mc = TextEditingController(text: '1.21.1');
    final pkg = TextEditingController();
    var loader = 'fabric';
    final ok = await dialog('Yeni profil', [
      field(name, 'Ad'),
      field(mc, 'Oyun sürümü'),
      DropdownButtonFormField<String>(
          value: loader,
          items: [for (final l in ['fabric', 'forge', 'neoforge', 'quilt']) DropdownMenuItem(value: l, child: Text(l))],
          onChanged: (v) => loader = v!),
      field(pkg, 'Hedef oyunun Android paket adı'),
    ]);
    if (!ok || name.text.trim().isEmpty) return;
    cfg['profiles'].add({
      'id': '${DateTime.now().millisecondsSinceEpoch}', 'name': name.text.trim(),
      'mc': mc.text.trim(), 'loader': loader, 'pkg': pkg.text.trim()
    });
    save();
  }

  Future<void> details(Map p) async {
    await navigator.currentState!.push(MaterialPageRoute(
        builder: (_) => StatefulBuilder(builder: (c, refresh) {
              final files = [for (final k in folders.keys) ...folder(p, k).listSync().whereType<File>()]
                  .where((f) => !f.path.endsWith('.part')).toList();
              return Scaffold(
                appBar: AppBar(title: Text(p['name'])),
                body: ListView(children: [
                  if (files.isEmpty) const ListTile(title: Text('Kurulu içerik yok')),
                  for (final f in files)
                    Card(child: ListTile(
                      title: Text(f.uri.pathSegments.last.replaceAll('.disabled', '')),
                      leading: Switch(
                          value: !f.path.endsWith('.disabled'),
                          onChanged: (on) {
                            f.renameSync(on ? f.path.replaceAll(RegExp(r'\.disabled$'), '') : '${f.path}.disabled');
                            refresh(() {});
                          }),
                      trailing: IconButton(
                          icon: const Icon(Icons.delete_outline),
                          onPressed: () async {
                            if (await dialog('Silinsin mi?', [])) {
                              f.deleteSync();
                              refresh(() {});
                            }
                          }),
                    )),
                ]),
              );
            })));
  }

  Widget library() => ListView(padding: const EdgeInsets.all(12), children: [
        FilledButton.icon(onPressed: newProfile, icon: const Icon(Icons.add), label: const Text('Yeni Profil')),
        for (final p in cfg['profiles'])
          Card(
              child: Column(children: [
            ListTile(
              title: Text(p['name'], style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
              subtitle: Text('${p['loader']} • ${p['mc']}'),
              onTap: () => details(p),
              trailing: IconButton(
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () async {
                    if (!await dialog('Profil ve dosyaları silinsin mi?', [])) return;
                    final d = Directory('${cfg['dir']}/profiles/${p['id']}');
                    if (d.existsSync()) d.deleteSync(recursive: true);
                    cfg['profiles'].remove(p);
                    save();
                  }),
            ),
            Padding(
                padding: const EdgeInsets.all(12),
                child: FilledButton(
                    style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                    onPressed: () => play(p),
                    child: const Text('OYNA'))),
          ])),
      ]);

  Widget discover() => Column(children: [
        Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
                controller: query,
                onSubmitted: (_) => search(),
                decoration: InputDecoration(
                    hintText: 'Ara…',
                    suffixIcon: IconButton(onPressed: search, icon: const Icon(Icons.search))))),
        Wrap(spacing: 8, children: [
          for (final e in {'mod': 'Modlar', 'map': 'Haritalar', 'resourcepack': 'Kaynak Paketleri'}.entries)
            ChoiceChip(
                label: Text(e.value),
                selected: type == e.key,
                onSelected: (_) {
                  type = e.key;
                  hits = [];
                  search();
                }),
        ]),
        if (profile != null)
          DropdownButton<String>(
              value: profile!['id'],
              items: [for (final p in cfg['profiles']) DropdownMenuItem<String>(value: p['id'], child: Text(p['name']))],
              onChanged: (v) {
                target = v;
                search();
              }),
        Expanded(
            child: loading
                ? const Center(child: CircularProgressIndicator())
                : hits.isEmpty
                    ? Center(child: Text(type == 'map' && cfg['manifest'] == ''
                        ? 'Haritalar için Ayarlar’dan manifest URL’si ekle.'
                        : 'Aramak için büyütece dokun.'))
                    : ListView(children: [
                        for (final h in hits)
                          Card(child: ListTile(
                            leading: SizedBox(width: 48, child: Image.network('${h['icon_url'] ?? ''}',
                                errorBuilder: (_, __, ___) => const Icon(Icons.extension))),
                            title: Text('${h['title']}'),
                            subtitle: Text('${h['description'] ?? ''}\n⬇ ${h['downloads'] ?? 0}',
                                maxLines: 3, overflow: TextOverflow.ellipsis),
                            trailing: FilledButton(onPressed: () => install(h), child: const Text('Kur')),
                          )),
                      ])),
      ]);

  Widget accounts() => ListView(padding: const EdgeInsets.all(12), children: [
        FilledButton(
            onPressed: () async {
              final c = TextEditingController();
              if (!await dialog('Kullanıcı adı', [field(c, '3-16: harf, rakam, _')])) return;
              final n = c.text.trim();
              if (!RegExp(r'^[A-Za-z0-9_]{3,16}$').hasMatch(n)) return say('Geçersiz ad');
              if (!cfg['accounts'].contains(n)) cfg['accounts'].add(n);
              cfg['account'] = n;
              save();
            },
            child: const Text('Hesap Ekle')),
        for (final n in cfg['accounts'])
          Card(child: ListTile(
            title: Text(n),
            leading: Icon(n == cfg['account'] ? Icons.check_circle : Icons.circle_outlined),
            onTap: () {
              cfg['account'] = n;
              save();
            },
            trailing: IconButton(
                icon: const Icon(Icons.delete_outline),
                onPressed: () {
                  cfg['accounts'].remove(n);
                  if (cfg['account'] == n) cfg['account'] = '';
                  save();
                }),
          )),
      ]);

  Widget settings() => ListView(padding: const EdgeInsets.all(16), children: [
        Text('RAM tercihi: ${(cfg['ram'] as num).round()} MB (hedef uygulama desteklerse)'),
        Slider(
            min: 512, max: 8192, divisions: 15,
            value: (cfg['ram'] as num).toDouble(),
            onChanged: (v) {
              cfg['ram'] = v;
              save();
            }),
        ListTile(
            title: const Text('Dosya dizini'),
            subtitle: Text(cfg['dir']),
            trailing: const Icon(Icons.folder_open),
            onTap: () async {
              if (!await Permission.manageExternalStorage.request().isGranted &&
                  !await Permission.storage.request().isGranted) {
                return say('Depolama izni verilmedi.');
              }
              final d = await FilePicker.platform.getDirectoryPath();
              if (d == null) return;
              cfg['dir'] = d;
              save();
              say('Eski dosyalar taşınmadı.');
            }),
        TextFormField(
            initialValue: cfg['manifest'],
            decoration: const InputDecoration(labelText: 'Özel manifest.json URL (boşsa Modrinth)'),
            onChanged: (v) {
              cfg['manifest'] = v.trim();
              hits = [];
              save();
            }),
        SwitchListTile(
            title: const Text('Mavi vurgu rengi'),
            value: cfg['blue'],
            onChanged: (v) {
              cfg['blue'] = v;
              save();
            }),
      ]);

  @override
  Widget build(BuildContext context) {
    final accent = Color(cfg['blue'] ? 0xff38bdf8 : 0xff1bd96a);
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      scaffoldMessengerKey: messenger,
      navigatorKey: navigator,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: accent, brightness: Brightness.dark)
            .copyWith(primary: accent, onPrimary: Colors.black),
        scaffoldBackgroundColor: const Color(0xff16181c),
        cardTheme: CardThemeData(
            color: const Color(0xff22252b),
            elevation: 4,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16))),
      ),
      home: Scaffold(
        appBar: AppBar(title: const Text('MACHINA LAUNCHER')),
        body: prefs == null || cfg['dir'] == ''
            ? const Center(child: CircularProgressIndicator())
            : [library, discover, accounts, settings][tab](),
        bottomNavigationBar: Column(mainAxisSize: MainAxisSize.min, children: [
          ValueListenableBuilder<double?>(
              valueListenable: progress,
              builder: (_, v, __) => v == null ? const SizedBox() : LinearProgressIndicator(value: v)),
          NavigationBar(
              selectedIndex: tab,
              onDestinationSelected: (i) => setState(() => tab = i),
              destinations: const [
                NavigationDestination(icon: Icon(Icons.grid_view), label: 'Kütüphane'),
                NavigationDestination(icon: Icon(Icons.explore), label: 'Keşfet'),
                NavigationDestination(icon: Icon(Icons.person), label: 'Hesaplar'),
                NavigationDestination(icon: Icon(Icons.settings), label: 'Ayarlar'),
              ]),
        ]),
      ),
    );
  }
}
