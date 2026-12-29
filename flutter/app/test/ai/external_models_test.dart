import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tl_core/tl_core.dart';
import 'package:twimshelf/ai/external_models.dart';
import 'package:twimshelf/l10n/l10n.dart';
import 'package:twimshelf/platform/secrets.dart';

const model = ExternalModel(
  id: 'ext:test',
  url: 'https://synthetic.invalid',
  model: 'synthetic',
);
Matcher failure(ExternalFailureKind kind) =>
    isA<ExternalFailure>().having((e) => e.kind, 'kind', kind);

// The list, the prompts and the addresses are the core's, tested there (core/src/ai/services.rs):
// here, what the app adds to them, over the real core with a library of its own.

class BrokenSecrets implements SecretBackend {
  @override
  Future<String?> read(String key) async => throw StateError('secret backend');
  @override
  Future<void> write(String key, String value) async =>
      throw StateError('secret backend');
  @override
  Future<void> delete(String key) async => throw StateError('secret backend');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SharedPreferences preferences;
  late Directory root;
  late SecretStore secrets;
  late ExternalModels models;
  setUp(() async {
    await L10n.load();
    SharedPreferences.setMockInitialValues({});
    preferences = await SharedPreferences.getInstance();
    secrets = SecretStore(MemorySecretBackend());
    root = await Directory.systemTemp.createTemp('twim-models-test-');
    expect(Core.open(root.path), isTrue);
    models = ExternalModels(preferences, secrets: secrets);
    await models.save(model);
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });
  test('a model without a prompt of its own has the default', () {
    expect(models.promptFor('m').toJson(), AiPrompt.defaults().toJson());
    expect(AiPrompt.defaults().prompt, isNotEmpty);
  });
  test('credential-bearing URL cannot enter model preferences', () async {
    await expectLater(
      models.save(
        const ExternalModel(
          id: 'ext:bad',
          url: 'https://host.invalid/?key=querySecret',
        ),
      ),
      throwsA(failure(ExternalFailureKind.badUrl)),
    );
    expect(
      Core.setting('ai.external'),
      isNot(contains('querySecret')),
    );
  });
  test(
    'models and their prompts are shared, secrets never',
    () async {
      await models.setApiKey(model, 'synthetic-key');
      const custom = AiPrompt(system: 'S2', prompt: 'custom', context: 'C', existing: 'E', vocabulary: 'V');
      await models.savePromptFor(model.id, custom);
      expect(models.promptFor(model.id).prompt, 'custom');
      expect(models.promptFor('other').prompt, AiPrompt.defaults().prompt);
      expect(Core.setting('ai.external'), contains('ext:test'));
      expect(Core.setting('ai.modelPrompt.${model.id}'), contains('custom'));
      expect('${Core.setting('ai.external')}${Core.setting('ai.modelPrompt.${model.id}')}', isNot(contains('synthetic-key')));
      expect(preferences.getKeys().map(preferences.get).join(), isNot(contains('synthetic-key')));
      expect(await models.apiKey(model), 'synthetic-key');
      await models.remove(model.id);
      expect(models.all, isEmpty);
      expect(
        (await secrets.read(
          'ai.key.${model.id}',
        ) as SecretValue<String?>).value,
        isNull,
      );
    },
  );
  test(
    'keys bind to normalized origin and never follow a changed service',
    () async {
      await models.setApiKey(model, 'key');
      expect(
        await models.apiKey(
          const ExternalModel(
            id: 'ext:test',
            url: 'https://SYNTHETIC.invalid:443/v1',
          ),
        ),
        'key',
      );
      for (final url in [
        'http://synthetic.invalid',
        'https://other.invalid',
        'https://synthetic.invalid:444',
      ]) {
        expect(
          await models.apiKey(ExternalModel(id: model.id, url: url)),
          isNull,
        );
      }
    },
  );
  test('legacy key binds once; unavailable secrets fail closed', () async {
    await secrets.write('ai.key.${model.id}', 'legacy');
    expect(await models.apiKey(model), 'legacy');
    expect(
      (await secrets.read(
        'ai.keyorigin.${model.id}',
      ) as SecretValue<String?>).value,
      model.origin,
    );
    final broken = ExternalModels(
      preferences,
      secrets: SecretStore(BrokenSecrets()),
    );
    await expectLater(
      broken.apiKey(model),
      throwsA(failure(ExternalFailureKind.secretsUnavailable)),
    );
    await expectLater(
      broken.setApiKey(model, 'secret'),
      throwsA(failure(ExternalFailureKind.secretsUnavailable)),
    );
  });
  test(
    'serial preference saves retain concurrent updates and native settings',
    () async {
      await Future.wait([
        models.save(const ExternalModel(id: 'ext:a', url: 'http://a.invalid')),
        models.save(const ExternalModel(id: 'ext:b', url: 'http://b.invalid')),
      ]);
      expect(models.all.map((m) => m.id), ['ext:test', 'ext:a', 'ext:b']);
      await models.setAutoTag(false);
      await models.setActiveTagger(model.id);
      expect(preferences.getBool('ai.autotag'), false);
      expect(preferences.getString('ai.tagger.id'), model.id);
      final generated = ExternalModel.create();
      expect(
        generated.id,
        matches(
          RegExp(
            r'^ext:[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
          ),
        ),
      );
    },
  );
}
