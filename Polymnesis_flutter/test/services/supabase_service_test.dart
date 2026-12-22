import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'package:polymnesis/models/models.dart';
import 'package:polymnesis/services/supabase_service.dart';

import '../helpers/test_helpers.dart';

/// Tests de la logique de GARDE de [SupabaseService] (statique).
///
/// Couverture :
///  - [SupabaseService.isReady] vaut `false` tant qu'aucune init réussie.
///  - [SupabaseService.initialize] refuse les credentials désactivés.
///  - [SupabaseService.initialize] refuse les credentials non configurés
///    (url/key vides) même avec `enabled:true`.
///  - [SupabaseService.reinitialize] refuse de même les credentials
///    désactivés / non configurés.
///  - [SupabaseService.fetchRemoteCards] / [upsertCard]
///    renvoient `null`/`false` SANS lever d'exception quand le service
///    n'est pas prêt.
///
/// NOTE: aucun réseau ni vrai `Supabase.initialize` n'est sollicité ici.
/// On ne teste QUE les branches de garde (jamais `enabled:true` avec une
/// url/key plausibles, ce qui tenterait une vraie initialisation Supabase).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SupabaseService - état initial', () {
    test('isReady est false avant toute initialisation', () {
      expect(SupabaseService.isReady, isFalse);
    });
  });

  group('SupabaseService.initialize - branches de garde', () {
    test(
      'credentials désactivés (enabled:false) => false, isReady false',
      () async {
        final creds = SyncCredentials(
          url: 'https://example.supabase.co',
          key: 'cle-quelconque',
          enabled: false,
        );

        final result = await SupabaseService.initialize(creds);

        expect(result, isFalse);
        expect(SupabaseService.isReady, isFalse);
      },
    );

    test(
      'credentials non configurés (url/key vides) avec enabled:true => false, '
      'isReady false',
      () async {
        final creds = SyncCredentials(url: '', key: '', enabled: true);

        // isConfigured == false (url et key vides) => garde déclenchée.
        expect(creds.isConfigured, isFalse);

        final result = await SupabaseService.initialize(creds);

        expect(result, isFalse);
        expect(SupabaseService.isReady, isFalse);
      },
    );

    test(
      'url vide mais key fournie (toujours non configuré) => false',
      () async {
        final creds = SyncCredentials(url: '', key: 'cle', enabled: true);

        expect(creds.isConfigured, isFalse);

        final result = await SupabaseService.initialize(creds);

        expect(result, isFalse);
        expect(SupabaseService.isReady, isFalse);
      },
    );
  });

  group('SupabaseService.reinitialize - branches de garde', () {
    test('credentials désactivés => false, isReady false', () async {
      final creds = SyncCredentials(
        url: 'https://example.supabase.co',
        key: 'cle-quelconque',
        enabled: false,
      );

      final result = await SupabaseService.reinitialize(creds);

      expect(result, isFalse);
      expect(SupabaseService.isReady, isFalse);
    });

    test('credentials non configurés (enabled:true, vides) => false', () async {
      final creds = SyncCredentials(url: '', key: '', enabled: true);

      final result = await SupabaseService.reinitialize(creds);

      expect(result, isFalse);
      expect(SupabaseService.isReady, isFalse);
    });
  });

  group('SupabaseService - opérations refusées quand non prêt', () {
    // Le service n'a jamais été initialisé avec succès (toutes les branches
    // ci-dessus remettent _isInitialized=false / _client=null), donc isReady
    // reste false et les opérations court-circuitent sans toucher au réseau.
    test('fetchRemoteCards renvoie null sans lever', () async {
      expect(SupabaseService.isReady, isFalse);

      final cards = await SupabaseService.fetchRemoteCards();

      expect(cards, isNull);
    });

    test('checkConnection renvoie false sans accès configuré', () async {
      expect(SupabaseService.isReady, isFalse);

      expect(await SupabaseService.checkConnection(), isFalse);
    });

    test('upsertCard renvoie false sans lever', () async {
      expect(SupabaseService.isReady, isFalse);

      final card = buildCard();
      final ok = await SupabaseService.upsertCard(card);

      expect(ok, isFalse);
    });
  });

  group('SupabaseService - lecture incrémentale des cartes', () {
    late SupabaseClient client;
    late List<http.Request> requests;
    late List<Map<String, dynamic>> responseRows;
    late int responseStatus;

    setUp(() {
      requests = [];
      responseRows = [];
      responseStatus = 200;
      client = SupabaseClient(
        'https://example.supabase.co',
        'anon-key',
        httpClient: MockClient((request) async {
          requests.add(request);
          final offset =
              int.tryParse(request.url.queryParameters['offset'] ?? '') ?? 0;
          final limit =
              int.tryParse(request.url.queryParameters['limit'] ?? '') ?? 1000;
          final rows = responseRows.skip(offset).take(limit).toList();
          return http.Response(
            responseStatus == 200
                ? jsonEncode(rows)
                : jsonEncode({'message': 'unavailable'}),
            responseStatus,
            headers: {
              'content-type': 'application/json',
              'content-range': '*/${responseRows.length}',
            },
            request: request,
          );
        }),
      );
      SupabaseService.setClientForTesting(client);
    });

    tearDown(() async {
      SupabaseService.setClientForTesting(null);
      await client.dispose();
    });

    test('vérifie l’accès Supabase avec une requête légère', () async {
      expect(await SupabaseService.checkConnection(), isTrue);
      expect(requests, hasLength(1));
      expect(requests.single.url.path, '/rest/v1/cards');
      expect(requests.single.url.queryParameters['select'], 'id');
      expect(requests.single.url.queryParameters['limit'], '1');
    });

    test('retourne false si Supabase ne répond pas', () async {
      responseStatus = 503;

      expect(await SupabaseService.checkConnection(), isFalse);
    });

    test('curseur transmis avec une borne inclusive', () async {
      const cursor = '2026-12-22T18:30:40.123456Z';
      responseRows = [_remoteRow('a', 100)];

      final cards = await SupabaseService.fetchRemoteCards(
        updatedSince: DateTime.parse(cursor),
      );

      expect(cards?.single.id, 'a');
      expect(requests, hasLength(1));
      expect(requests.single.url.queryParameters['updated_at'], 'gte.$cursor');
      final order = requests.single.url.queryParameters['order']!;
      expect(order, startsWith('updated_at.asc'));
      expect(order, contains('id.asc'));
    });

    test('récupère uniquement les cartes demandées par identifiant', () async {
      responseRows = [_remoteRow('a', 100)];

      final cards = await SupabaseService.fetchRemoteCardsByIds(['a']);

      expect(cards?.map((card) => card.id), ['a']);
      expect(requests, hasLength(1));
      expect(requests.single.url.queryParameters['id'], 'in.("a")');
    });

    test(
      'une synchronisation complète pagine au-delà de 1000 cartes',
      () async {
        responseRows = List.generate(
          1001,
          (index) => _remoteRow('$index', index),
        );

        final cards = await SupabaseService.fetchRemoteCards();

        expect(cards, hasLength(1001));
        expect(requests, hasLength(2));
        expect(requests.first.url.queryParameters['offset'], '0');
        expect(requests.last.url.queryParameters['offset'], '1000');
        expect(
          requests.every(
            (request) => !request.url.queryParameters.containsKey('updated_at'),
          ),
          isTrue,
        );
      },
    );
  });
}

Map<String, dynamic> _remoteRow(String id, int createdAt) => {
  'id': id,
  'updated_at': '2026-12-22T18:30:40.123456Z',
  'data': {
    'answer': 'Answer $id',
    'theme': 'cultureG',
    'createdAt': createdAt,
    'triggers': <String>[],
  },
};
