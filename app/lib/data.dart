import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'ads.dart' show adFreeKey;
import 'billing.dart';
import 'domain.dart';

const apiUrl = String.fromEnvironment('API_URL');
const supabaseUrl = String.fromEnvironment('SUPABASE_URL');
const supabaseKey = String.fromEnvironment('SUPABASE_PUBLISHABLE_KEY');
const siteUrl = String.fromEnvironment('SITE_URL');
bool get configured =>
    apiUrl.isNotEmpty && supabaseUrl.isNotEmpty && supabaseKey.isNotEmpty;

/// A page of the site, such as the privacy policy. The web app links to its
/// own origin; Android needs SITE_URL and gets null without it.
Uri? sitePage(String page) {
  if (kIsWeb) return Uri.base.resolve('/$page');
  if (siteUrl.isEmpty) return null;
  return Uri.parse('${siteUrl.replaceAll(RegExp(r'/$'), '')}/$page');
}

final privacyPolicy = sitePage('privacidade.html');

const resources = [
  'babies',
  'entries',
  'settlements',
  'debts',
  'goals',
  'goal_options',
  'goal_option_prices',
  'gift_lists',
  'gift_contributions',
  'gift_contribution_items',
  'measurements',
  'health_events',
];

class Store extends ChangeNotifier {
  final bool demo;
  final http.Client _client = http.Client();
  final Map<String, List<Json>> data = {};
  List<Json> households = [];
  List<Json> members = [];
  String? householdId;
  // Whether someone in this family bought Plus, which opens the gift list.
  bool plus = false;
  bool loading = false;
  bool _disposed = false;
  int _refreshVersion = 0;
  String? error;
  Store({this.demo = false}) {
    if (demo) _seed();
    final user = configured && !demo
        ? Supabase.instance.client.auth.currentUser?.id
        : null;
    if (buysPlus && user != null) {
      billing = PlayBilling(
        userId: user,
        send: (product, token) async =>
            (await sendPlusPurchase(product, token)).state,
      );
    }
  }

  /// Google Play Billing, in the Android app with an account. Null elsewhere.
  PlayBilling? billing;
  List<Json> rows(String name) => data[name] ?? [];
  String get familyName =>
      households
          .where((r) => r['id'] == householdId)
          .map((r) => r['name'] as String)
          .firstOrNull ??
      'Sua família';
  bool get isOwner {
    final me = demo ? null : Supabase.instance.client.auth.currentUser?.id;
    final family = households.where((h) => h['id'] == householdId);
    return me != null && family.any((h) => h['owner_id'] == me);
  }

  /// E-mail of the signed-in account. The demonstration has none.
  String? get email =>
      demo ? null : Supabase.instance.client.auth.currentUser?.email;
  bool get canDeleteAccount => !demo;

  /// Deletes the account on the server and ends the session here. Families
  /// shared with other people stay with them; the others go with their data.
  ///
  /// The password is checked with a fresh sign-in first: the API only deletes
  /// an account whose last sign-in has just happened.
  Future<void> deleteAccount(String password) async {
    if (demo) throw Exception('A demonstração não tem conta para excluir.');
    final auth = Supabase.instance.client.auth;
    final address = email;
    if (address == null) throw Exception('Entre na sua conta novamente.');
    try {
      await auth.signInWithPassword(email: address, password: password);
    } on AuthException catch (e) {
      throw Exception(
        e.code == 'invalid_credentials'
            ? 'Senha incorreta.'
            : 'Não foi possível confirmar sua senha. Tente novamente.',
      );
    }
    await request('DELETE', 'account');
    // The account no longer exists, so only the local session is cleared.
    await auth.signOut(scope: SignOutScope.local);
  }

  Future<dynamic> request(String method, String path, [Json? body]) async {
    if (!configured) {
      throw Exception('Configure a conexão antes de salvar dados reais.');
    }
    var session = Supabase.instance.client.auth.currentSession;
    if (session == null) throw Exception('Entre na sua conta.');
    if (session.isExpired) {
      await Supabase.instance.client.auth.refreshSession();
      session = Supabase.instance.client.auth.currentSession;
    }
    final req = http.Request(
      method,
      Uri.parse('${apiUrl.replaceAll(RegExp(r'/$'), '')}/v1/$path'),
    );
    req.headers.addAll({
      'Authorization': 'Bearer ${session?.accessToken}',
      'Content-Type': 'application/json',
    });
    if (body != null) req.body = jsonEncode(body);
    final http.Response response;
    try {
      response = await http.Response.fromStream(
        await _client.send(req).timeout(const Duration(seconds: 30)),
      );
    } on TimeoutException {
      throw Exception('O servidor demorou para responder. Tente novamente.');
    } on http.ClientException {
      throw Exception('Sem conexão com o servidor. Tente novamente.');
    }
    if (response.statusCode >= 400) {
      throw Exception(_errorText(response.body));
    }
    return response.body.isEmpty ? null : jsonDecode(response.body);
  }

  Future<List<Json>> _load(String resource, {String? familyId}) async {
    final all = <Json>[];
    for (var offset = 0; ; offset += 200) {
      final query = resource == 'households'
          ? '?offset=$offset'
          : '?household_id=$familyId&offset=$offset';
      final page = (await request('GET', 'data/$resource$query') as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
      all.addAll(page);
      if (page.length < 200) return all;
    }
  }

  Future<List<Json>> _members(String? familyId) async {
    final result = await request('POST', 'rpc/list_members', {
      'p_household_id': familyId,
    });
    return (result as List)
        .map((e) => Map<String, dynamic>.from(e as Map))
        .toList();
  }

  Future<void> refresh() async {
    if (_disposed) return;
    if (demo) {
      notifyListeners();
      return;
    }
    loading = true;
    final version = ++_refreshVersion;
    error = null;
    notifyListeners();
    try {
      final families = await _load('households');
      if (_disposed || version != _refreshVersion) return;
      households = families;
      if (!households.any((e) => e['id'] == householdId)) {
        householdId = households.firstOrNull?['id'] as String?;
      }
      if (householdId != null) {
        final selected = householdId;
        final loaded = await Future.wait([
          for (final r in resources) _load(r, familyId: selected),
          _members(selected),
          request('POST', 'rpc/household_has_plus', {
            'p_household_id': selected,
          }),
        ]);
        if (_disposed || version != _refreshVersion) return;
        for (var i = 0; i < resources.length; i++) {
          data[resources[i]] = loaded[i];
        }
        members = loaded[resources.length] as List<Json>;
        plus = loaded.last == true;
        unawaited(_rememberPlus(plus));
      } else {
        data.clear();
        members = [];
        plus = false;
      }
    } catch (e) {
      if (_disposed || version != _refreshVersion) return;
      data.clear();
      members = [];
      error = cleanError(e);
    }
    loading = false;
    notifyListeners();
  }

  Future<void> selectFamily(String id) async {
    householdId = id;
    data.clear();
    await refresh();
  }

  /// Creates a record, or changes the one with [id]. Returns the record as
  /// saved, with the values the database filled in.
  Future<Json?> save(
    String resource,
    Json values, {
    String? id,
    bool reload = true,
  }) async {
    if (demo) {
      final list = data.putIfAbsent(resource, () => []);
      final Json row;
      Json? old;
      if (id == null) {
        if (resource == 'goal_options' &&
            rows(
                  resource,
                ).where((o) => o['goal_id'] == values['goal_id']).length >=
                maxOptions(plus)) {
          throw Exception(
            'Cada item aceita até 5 opções, ou 10 com o Ninho Plus',
          );
        }
        row = {
          ...values,
          'id': DateTime.now().microsecondsSinceEpoch.toString(),
          'household_id': householdId,
          'created_at': DateTime.now().toUtc().toIso8601String(),
        };
        list.add(row);
      } else {
        final i = list.indexWhere((e) => e['id'] == id);
        old = list[i];
        row = list[i] = {...old, ...values};
      }
      if (resource == 'goal_options') _demoOption(row, old);
      if (resource == 'goals') _demoBudget(row);
      notifyListeners();
      return row;
    }
    final result = await request(
      id == null ? 'POST' : 'PATCH',
      'data/$resource${id == null ? '' : '/$id'}',
      {...values, if (id == null) 'household_id': householdId},
    );
    if (reload) await refresh();
    return result is List && result.isNotEmpty
        ? Map<String, dynamic>.from(result.first as Map)
        : null;
  }

  /// What a store's page says about a product: title, description, image,
  /// store, price and list price. Any of them may be missing.
  Future<Json> preview(String url) async {
    if (demo) {
      throw Exception(
        'Na demonstração, foto e preço não são buscados. Preencha à mão.',
      );
    }
    final result = await request('POST', 'preview', {'url': url});
    return Map<String, dynamic>.from(result as Map);
  }

  /// Photos at the top of gift lists, kept in memory in the demo.
  final demoCovers = <String, Uint8List>{};

  /// Puts [photo] at the top of the gift list, or takes the photo off when
  /// it is null. The photo goes to Storage under the family's folder with a
  /// random name; the old one is removed once the list points to the new one.
  Future<void> setCover(
    Json list,
    ({Uint8List bytes, String ext})? photo,
  ) async {
    final old = '${list['cover_path'] ?? ''}';
    final path = photo == null
        ? ''
        : '${list['household_id']}/${randomId()}.${photo.ext}';
    final bucket = demo
        ? null
        : Supabase.instance.client.storage.from(coverBucket);
    if (photo != null) {
      if (demo) {
        demoCovers[path] = photo.bytes;
      } else {
        await bucket!.uploadBinary(
          path,
          photo.bytes,
          fileOptions: FileOptions(
            contentType: photo.ext == 'jpg'
                ? 'image/jpeg'
                : 'image/${photo.ext}',
            cacheControl: '31536000',
          ),
        );
      }
    }
    try {
      await save('gift_lists', {'cover_path': path}, id: list['id'] as String);
    } catch (_) {
      if (path.isNotEmpty) await _dropCover(path);
      rethrow;
    }
    if (old.isNotEmpty) await _dropCover(old);
  }

  Future<void> _dropCover(String path) async {
    if (demo) {
      demoCovers.remove(path);
      return;
    }
    try {
      await Supabase.instance.client.storage.from(coverBucket).remove([path]);
    } catch (_) {
      // A file left behind only takes space; the list no longer shows it.
    }
  }

  /// Where the photo at the top of a gift list is shown from. Null without a
  /// photo, and in the demo, which shows [demoCovers] instead.
  String? coverUrl(Json list) {
    final path = '${list['cover_path'] ?? ''}';
    if (path.isEmpty || demo) return null;
    return Supabase.instance.client.storage
        .from(coverBucket)
        .getPublicUrl(path);
  }

  /// Keeps on the device whether this family has Plus, so the next launch
  /// knows to skip the ad before anything loads.
  Future<void> _rememberPlus(bool value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(adFreeKey, value);
    } catch (_) {
      // Without it, the next launch may show one more ad.
    }
  }

  /// Sends a Google Play purchase of Plus to the server, which checks it with
  /// Google. Says whether Plus is on now and the purchase's state: purchased,
  /// pending or canceled.
  Future<({bool plus, String state})> sendPlusPurchase(
    String productId,
    String token,
  ) async {
    final result =
        await request('POST', 'plus/google', {
              'product_id': productId,
              'purchase_token': token,
            })
            as Map;
    await refresh();
    return (
      plus: result['plus'] == true,
      state: result['state'] as String? ?? '',
    );
  }

  // The demonstration has no database, so these do what its triggers do.
  void _demoOption(Json o, Json? old) {
    final price = maybe(o, 'price_cents');
    final list = maybe(o, 'list_price_cents');
    final changed =
        old == null ||
        price != maybe(old, 'price_cents') ||
        list != maybe(old, 'list_price_cents');
    if (old != null && old['price_cents'] != null && price != null && changed) {
      o['previous_price_cents'] = old['price_cents'];
      o['previous_list_price_cents'] = old['list_price_cents'];
      o['price_changed_at'] = DateTime.now().toUtc().toIso8601String();
    }
    if (price != null && changed) {
      data.putIfAbsent('goal_option_prices', () => []).add({
        'id': 'p${DateTime.now().microsecondsSinceEpoch}',
        'option_id': o['id'],
        'recorded_at': DateTime.now().toUtc().toIso8601String(),
        'price_cents': price,
        'list_price_cents': list,
      });
    }
    final goal = rows(
      'goals',
    ).where((g) => g['id'] == o['goal_id']).firstOrNull;
    if (goal == null) return;
    goal['chosen_option_id'] ??= o['id'];
    _demoBudget(goal);
  }

  void _demoBudget(Json goal) {
    final chosen = rows(
      'goal_options',
    ).where((o) => o['id'] == goal['chosen_option_id']).firstOrNull;
    final price = chosen == null ? null : maybe(chosen, 'price_cents');
    if (price != null) goal['target_cents'] = price * number(goal, 'quantity');
  }

  Future<void> remove(String resource, String id) async {
    if (demo) {
      data[resource]?.removeWhere((e) => e['id'] == id);
      if (resource == 'goals') {
        final gone = rows('goal_options').where((o) => o['goal_id'] == id);
        final ids = {for (final o in gone) o['id']};
        data['goal_options']?.removeWhere((o) => ids.contains(o['id']));
        data['goal_option_prices']?.removeWhere(
          (h) => ids.contains(h['option_id']),
        );
      }
      if (resource == 'goal_options') {
        data['goal_option_prices']?.removeWhere((h) => h['option_id'] == id);
        for (final g in rows(
          'goals',
        ).where((g) => g['chosen_option_id'] == id)) {
          final next = optionsOf({
            'id': g['id'],
          }, rows('goal_options')).firstOrNull;
          g['chosen_option_id'] = next?['id'];
          _demoBudget(g);
        }
      }
      notifyListeners();
      return;
    }
    await request('DELETE', 'data/$resource/$id');
    await refresh();
  }

  Future<dynamic> rpc(String name, Json args) async {
    if (demo) {
      if (name == 'settle_entry') {
        data['settlements']!.removeWhere(
          (e) =>
              e['entry_id'] == args['p_entry_id'] &&
              e['occurrence'] == args['p_occurrence'],
        );
        if (args['p_paid'] == true) {
          final entry = rows(
            'entries',
          ).firstWhere((e) => e['id'] == args['p_entry_id']);
          data['settlements']!.add({
            'id': DateTime.now().microsecondsSinceEpoch.toString(),
            'entry_id': entry['id'],
            'occurrence': args['p_occurrence'],
            'amount_cents': entry['amount_cents'],
          });
        }
      } else if (name == 'buy_goal') {
        final g = rows('goals').firstWhere((e) => e['id'] == args['p_goal_id']);
        g['acquired'] = number(g, 'acquired') + (args['p_quantity'] as int);
        g['saved_cents'] =
            (number(g, 'saved_cents') - (args['p_cost_cents'] as int)).clamp(
              0,
              99999999999,
            );
        if ((args['p_cost_cents'] as int) > 0) {
          _demoExpense(
            g['title'] as String,
            args['p_cost_cents'] as int,
            args['p_date'] as String,
            'Enxoval',
          );
        }
      } else if (name == 'decide_gift') {
        final c = rows(
          'gift_contributions',
        ).firstWhere((e) => e['id'] == args['p_id']);
        final status = args['p_status'] as String;
        final sign = status == 'confirmed'
            ? 1
            : c['status'] == 'confirmed'
            ? -1
            : 0;
        if (c['status'] != status && sign != 0) {
          for (final i in rows(
            'gift_contribution_items',
          ).where((i) => i['contribution_id'] == c['id'])) {
            final g = rows('goals').where((g) => g['id'] == i['goal_id']);
            for (final goal in g) {
              goal['saved_cents'] =
                  (number(goal, 'saved_cents') +
                          sign * number(i, 'amount_cents'))
                      .clamp(0, 99999999999);
            }
          }
        }
        c['status'] = status;
      } else if (name == 'record_health_cost') {
        final e = rows(
          'health_events',
        ).firstWhere((e) => e['id'] == args['p_event_id']);
        e['expense_entry_id'] = _demoExpense(
          e['title'] as String,
          args['p_amount_cents'] as int,
          args['p_date'] as String,
          'Saúde',
        );
      } else {
        throw Exception('Essa ação exige uma conta real.');
      }
      notifyListeners();
      return null;
    }
    final result = await request('POST', 'rpc/$name', args);
    if (name == 'create_household' || name == 'accept_invite') {
      householdId = result as String?;
    }
    await refresh();
    return result;
  }

  String _demoExpense(String title, int amount, String date, String category) {
    final id = DateTime.now().microsecondsSinceEpoch.toString();
    data['entries']!.add({
      'id': id,
      'title': title,
      'amount_cents': amount,
      'start_date': date,
      'recurrence': 'once',
      'kind': 'expense',
      'category': category,
    });
    data['settlements']!.add({
      'id': 's$id',
      'entry_id': id,
      'occurrence': date,
      'amount_cents': amount,
    });
    return id;
  }

  void _seed() {
    final now = DateTime.now();
    String day(int d) => iso(DateTime(now.year, now.month, d));
    householdId = 'demo';
    plus = true;
    households = [
      {'id': 'demo', 'name': 'Família de exemplo'},
    ];
    data['entries'] = [
      {
        'id': '1',
        'title': 'Salário mensal',
        'kind': 'income',
        'category': 'Salário',
        'amount_cents': 648730,
        'start_date': day(5),
        'recurrence': 'monthly',
      },
      {
        'id': '2',
        'title': 'Renda do trabalho autônomo',
        'kind': 'income',
        'category': 'Trabalho',
        'amount_cents': 231840,
        'start_date': day(10),
        'recurrence': 'monthly',
      },
      {
        'id': '3',
        'title': 'Aluguel',
        'kind': 'expense',
        'category': 'Moradia',
        'amount_cents': 184736,
        'start_date': day(10),
        'recurrence': 'monthly',
      },
      {
        'id': '4',
        'title': 'Supermercado',
        'kind': 'expense',
        'category': 'Alimentação',
        'amount_cents': 118390,
        'start_date': day(15),
        'recurrence': 'monthly',
      },
      {
        'id': '5',
        'title': 'Internet e energia',
        'kind': 'expense',
        'category': 'Casa',
        'amount_cents': 41763,
        'start_date': day(20),
        'recurrence': 'monthly',
      },
      {
        'id': '6',
        'title': 'Ultrassom',
        'kind': 'expense',
        'category': 'Saúde',
        'amount_cents': 23650,
        'start_date': day(22),
        'recurrence': 'once',
      },
      {
        'id': '7',
        'title': 'Parcela do financiamento',
        'kind': 'expense',
        'category': 'Dívidas',
        'amount_cents': 61248,
        'start_date': day(25),
        'recurrence': 'monthly',
      },
    ];
    data['settlements'] = [
      {
        'id': 's1',
        'entry_id': '1',
        'occurrence': day(5),
        'amount_cents': 648730,
      },
      {
        'id': 's3',
        'entry_id': '3',
        'occurrence': day(10),
        'amount_cents': 184736,
      },
    ];
    data['goals'] = [
      {
        'id': 'g1',
        'title': 'Berço e colchão',
        'priority': 'essential',
        'target_cents': 138990,
        'saved_cents': 74215,
        'quantity': 1,
        'acquired': 0,
        'target_date': iso(now.add(const Duration(days: 90))),
        'notes': 'Conferir certificação e medidas.',
        'category': 'Quarto',
        'sort_order': 0,
        'chosen_option_id': 'o1',
      },
      {
        'id': 'g2',
        'title': 'Roupas para os primeiros meses',
        'priority': 'essential',
        'target_cents': 58670,
        'saved_cents': 21430,
        'quantity': 20,
        'acquired': 5,
        'target_date': iso(now.add(const Duration(days: 120))),
        'category': 'Roupas',
        'sort_order': 1,
      },
      {
        'id': 'g3',
        'title': 'Carrinho compacto',
        'priority': 'comfort',
        'target_cents': 174990,
        'saved_cents': 38520,
        'quantity': 1,
        'acquired': 0,
        'target_date': iso(now.add(const Duration(days: 150))),
        'category': 'Passeio',
        'sort_order': 2,
        'chosen_option_id': 'o4',
      },
    ];
    String ago(int days) =>
        now.subtract(Duration(days: days)).toUtc().toIso8601String();
    Json option(
      String id,
      String goal,
      String title,
      String store,
      int price, {
      int? list,
      int? previous,
      int? previousList,
      int changed = 0,
      String description = '',
    }) => {
      'id': id,
      'goal_id': goal,
      'title': title,
      'url': 'https://example.com/ninho/$id',
      'image_url': '',
      'description': description,
      'store': store,
      'price_cents': price,
      'list_price_cents': list,
      'notes': '',
      'previous_price_cents': previous,
      'previous_list_price_cents': previousList,
      'price_changed_at': previous == null ? null : ago(changed),
      'checked_at': ago(0),
      'check_failed': false,
      'created_at': ago(30),
    };
    data['goal_options'] = [
      option(
        'o1',
        'g1',
        'Berço multifuncional com colchão',
        'Loja Exemplo',
        138990,
        list: 159990,
        previous: 145990,
        previousList: 159990,
        changed: 1,
        description: 'Vira cama infantil. Colchão D18 incluso.',
      ),
      option(
        'o2',
        'g1',
        'Berço americano e colchão',
        'Casa Exemplo',
        112900,
        description: 'Três alturas de estrado.',
      ),
      option(
        'o3',
        'g1',
        'Berço com gaveteiro',
        'Mercado Exemplo',
        179900,
        list: 199900,
        description: 'Gaveteiro e trocador acoplados.',
      ),
      option(
        'o4',
        'g3',
        'Carrinho de passeio compacto',
        'Loja Exemplo',
        174990,
        previous: 169990,
        changed: 2,
        description: 'Fecha com uma mão e cabe no porta-malas.',
      ),
      option(
        'o5',
        'g3',
        'Travel system com bebê conforto',
        'Casa Exemplo',
        249990,
        list: 279990,
        description: 'Carrinho, bebê conforto e base para o carro.',
      ),
    ];
    data['goal_option_prices'] = [
      for (final (i, (id, days, price, list)) in [
        ('o1', 30, 152990, 159990),
        ('o1', 18, 149990, 159990),
        ('o1', 9, 145990, 159990),
        ('o1', 1, 138990, 159990),
        ('o2', 30, 112900, null),
        ('o3', 30, 179900, 199900),
        ('o4', 30, 169990, null),
        ('o4', 2, 174990, null),
        ('o5', 30, 249990, 279990),
      ].indexed)
        {
          'id': 'p$i',
          'option_id': id,
          'recorded_at': ago(days),
          'price_cents': price,
          'list_price_cents': list,
        },
    ];
    data['gift_lists'] = [
      {
        'id': 'l1',
        'slug': 'exemplo',
        'published': true,
        'template': 'cards',
        'palette': 'pessego',
        'title': 'Enxoval do papai Pedro e da mamãe Ana',
        'message':
            'A gente está montando o cantinho do bebê com muito carinho. Qualquer ajuda, inteira ou um pedacinho, já deixa tudo mais leve.',
        'show_prices': true,
        'allow_partial': true,
        'pix_key': 'ana.pedro@exemplo.com',
        'pix_name': 'Ana Souza',
        'pix_city': 'Recife',
      },
    ];
    data['gift_contributions'] = [
      {
        'id': 'c1',
        'list_id': 'l1',
        'name': 'Tia Rosa',
        'message': 'Com muito carinho para o bebê!',
        'amount_cents': 50000,
        'status': 'pending',
        'created_at': ago(0),
      },
      {
        'id': 'c2',
        'list_id': 'l1',
        'name': 'Vó Lúcia',
        'message': '',
        'amount_cents': 12000,
        'status': 'confirmed',
        'created_at': ago(3),
      },
    ];
    data['gift_contribution_items'] = [
      {
        'id': 'ci1',
        'contribution_id': 'c1',
        'goal_id': 'g1',
        'title': 'Berço e colchão',
        'amount_cents': 50000,
      },
      {
        'id': 'ci2',
        'contribution_id': 'c2',
        'goal_id': 'g2',
        'title': 'Roupas para os primeiros meses',
        'amount_cents': 12000,
      },
    ];
    data['debts'] = [
      {
        'id': 'd1',
        'title': 'Financiamento',
        'creditor': 'Exemplo',
        'balance_cents': 551232,
        'installment_cents': 61248,
        'due_day': 25,
        'notes': 'Parcela já cadastrada em Finanças.',
      },
    ];
    data['babies'] = [
      {
        'id': 'b1',
        'name': 'Nosso bebê',
        'due_date': iso(now.add(const Duration(days: 200))),
        'birth_date': null,
        'notes': '',
      },
    ];
    data['measurements'] = [];
    data['health_events'] = [
      {
        'id': 'h1',
        'baby_id': 'b1',
        'title': 'Consulta de pré-natal',
        'event_type': 'appointment',
        'event_date': iso(now.add(const Duration(days: 9))),
        'provider': 'Clínica de exemplo',
        'completed': false,
        'notes': '',
      },
    ];
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    billing?.dispose();
    _disposed = true;
    _refreshVersion++;
    _client.close();
    super.dispose();
  }
}

String cleanError(Object e) => e.toString().replaceFirst('Exception: ', '');

/// A sign-in, sign-up or password failure in Portuguese. Supabase Auth
/// answers in English, so its error code picks the text. Anything that is
/// not an answer from Auth reads as a connection problem.
String authError(Object e) {
  if (e is! AuthException || e is AuthRetryableFetchException) {
    return 'Não foi possível conectar. Tente novamente.';
  }
  return switch (e.code) {
    'invalid_credentials' => 'E-mail ou senha incorretos.',
    'email_not_confirmed' =>
      'Confirme seu e-mail pelo link que enviamos e tente de novo.',
    'user_already_exists' || 'email_exists' =>
      'Já existe uma conta com este e-mail. Entre com sua senha.',
    'weak_password' => 'Escolha uma senha mais forte, com letras e números.',
    'same_password' => 'Use uma senha diferente da atual.',
    'email_address_invalid' ||
    'validation_failed' => 'Confira o e-mail digitado.',
    'signup_disabled' => 'Novos cadastros estão fechados no momento.',
    'over_email_send_rate_limit' || 'over_request_rate_limit' =>
      'Muitas tentativas seguidas. Aguarde alguns minutos e tente de novo.',
    'session_expired' ||
    'session_not_found' ||
    'refresh_token_not_found' => 'Sua sessão expirou. Entre de novo.',
    _ => 'Não foi possível concluir. Tente novamente.',
  };
}

String _errorText(String body) {
  try {
    final result = jsonDecode(body);
    final error = result is Map ? result['error'] : null;
    if (error is String) return error;
  } on FormatException {
    // Proxies and the host may answer with HTML, for example while waking up.
  }
  return 'Não foi possível concluir. Tente novamente.';
}

/// The public Storage bucket of the photos at the top of gift lists.
const coverBucket = 'gift-covers';

/// A random version 4 UUID, as the database expects in file names.
String randomId() {
  final r = Random.secure();
  final b = List<int>.generate(16, (_) => r.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-'
      '${h.substring(16, 20)}-${h.substring(20)}';
}
