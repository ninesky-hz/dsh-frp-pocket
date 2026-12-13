import 'package:dsh_frp_app/models/model_catalog.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ModelSelection', () {
    test('tryParse：provider 与 model 都非空才算有效，effort 可缺', () {
      final full = ModelSelection.tryParse(<String, Object?>{
        'provider': 'deepseek',
        'model': 'deepseek-chat',
        'reasoningEffort': 'low',
      });
      expect(full, isNotNull);
      expect(full!.provider, 'deepseek');
      expect(full.model, 'deepseek-chat');
      expect(full.reasoningEffort, 'low');

      final noEffort = ModelSelection.tryParse(<String, Object?>{
        'provider': 'deepseek',
        'model': 'deepseek-chat',
      });
      expect(noEffort, isNotNull);
      expect(noEffort!.reasoningEffort, isNull);

      expect(
        ModelSelection.tryParse(<String, Object?>{'model': 'deepseek-chat'}),
        isNull,
      );
      expect(
        ModelSelection.tryParse(<String, Object?>{'provider': '  '}),
        isNull,
      );
      expect(ModelSelection.tryParse('not a map'), isNull);
      expect(ModelSelection.tryParse(null), isNull);
    });

    test('args：effort 只在真的给了时才出现，供 selectModel 直接展开', () {
      expect(
        const ModelSelection(provider: 'p', model: 'm').args,
        <String, Object?>{'provider': 'p', 'model': 'm'},
      );
      expect(
        const ModelSelection(
          provider: 'p',
          model: 'm',
          reasoningEffort: 'high',
        ).args,
        <String, Object?>{'provider': 'p', 'model': 'm', 'reasoningEffort': 'high'},
      );
    });

    test('sameAs / sameRouteAs：effort 只影响 sameAs', () {
      const a = ModelSelection(
        provider: 'p',
        model: 'm',
        reasoningEffort: 'low',
      );
      const b = ModelSelection(
        provider: 'p',
        model: 'm',
        reasoningEffort: 'high',
      );
      const c = ModelSelection(provider: 'p', model: 'm2');

      expect(a.sameAs(b), isFalse);
      expect(a.sameRouteAs(b), isTrue);
      expect(a.sameRouteAs(c), isFalse);
      expect(a.sameAs(null), isFalse);
      expect(a.sameRouteAs(null), isFalse);
    });
  });

  group('ModelCatalog', () {
    Map<String, Object?> fullJson() => <String, Object?>{
      'default': <String, Object?>{
        'provider': 'deepseek',
        'model': 'deepseek-chat',
        'reasoningEffort': 'low',
      },
      'routableProviders': <Object?>['deepseek', 'anthropic'],
      'groups': <Object?>[
        <String, Object?>{
          'id': 'deepseek',
          'name': 'DeepSeek',
          'models': <Object?>[
            <String, Object?>{
              'id': 'deepseek-chat',
              'name': 'DeepSeek Chat',
              'description': '通用对话',
              'reasoning': <String, Object?>{
                'efforts': <Object?>[
                  <String, Object?>{'id': 'low', 'name': '省流'},
                  <String, Object?>{'id': 'high', 'name': '深度', 'description': '更慢但更稳'},
                ],
                'defaultEffort': 'low',
              },
            },
            <String, Object?>{'id': 'deepseek-reasoner', 'name': 'Reasoner'},
          ],
        },
        <String, Object?>{
          'id': 'anthropic',
          'name': 'Anthropic',
          'models': <Object?>[
            <String, Object?>{'id': 'claude-sonnet', 'name': 'Claude Sonnet'},
          ],
        },
      ],
      'failures': <Object?>[
        <String, Object?>{'id': 'openai', 'name': 'OpenAI', 'message': 'key 缺失'},
      ],
    };

    test('fromJson：default/groups/failures 全解析，findModel 按 provider 找', () {
      final catalog = ModelCatalog.fromJson(fullJson());

      expect(catalog.isEmpty, isFalse);
      expect(catalog.isNotEmpty, isTrue);
      expect(catalog.defaultSelection?.provider, 'deepseek');
      expect(catalog.defaultSelection?.model, 'deepseek-chat');
      expect(catalog.defaultSelection?.reasoningEffort, 'low');
      expect(catalog.groups, hasLength(2));
      expect(catalog.failures, hasLength(1));

      final chat = catalog.findModel('deepseek', 'deepseek-chat');
      expect(chat, isNotNull);
      expect(chat!.label, 'DeepSeek Chat');
      expect(chat.hasReasoning, isTrue);
      expect(chat.defaultEffort, 'low');
      expect(chat.reasoningEfforts.map((e) => e.id), <String>['low', 'high']);

      final reasoner = catalog.findModel('deepseek', 'deepseek-reasoner');
      expect(reasoner!.hasReasoning, isFalse);

      expect(catalog.findModel('nope', 'x'), isNull);
      expect(catalog.groupById(null), isNull);
      expect(catalog.groupById('anthropic')?.name, 'Anthropic');
    });

    test('空回包 / 只有 failures：算没有模型服务，findModel 找不到', () {
      expect(const ModelCatalog.empty().isEmpty, isTrue);
      expect(const ModelCatalog.empty().isNotEmpty, isFalse);
      expect(const ModelCatalog.empty().findModel('a', 'b'), isNull);

      final onlyFailures = ModelCatalog.fromJson(<String, Object?>{
        'failures': <Object?>[
          <String, Object?>{'id': 'openai', 'message': 'down'},
        ],
      });
      expect(onlyFailures.isEmpty, isTrue);
      expect(onlyFailures.failures.single.label, 'openai');
    });

    test('坏条目逐项跳过：缺 id 的 group/model/failure 不参与', () {
      final catalog = ModelCatalog.fromJson(<String, Object?>{
        'groups': <Object?>[
          <String, Object?>{'name': '没 id'},
          <String, Object?>{
            'id': 'deepseek',
            'name': 'DeepSeek',
            'models': <Object?>[
              <String, Object?>{'name': '没 id 的模型'},
              <String, Object?>{'id': 'deepseek-chat', 'name': 'Chat'},
              'not a map',
            ],
          },
        ],
        'failures': <Object?>[
          <String, Object?>{'name': '没 id 的失败'},
          <String, Object?>{'id': 'openai', 'name': 'OpenAI'},
        ],
      });
      expect(catalog.groups.single.id, 'deepseek');
      expect(catalog.groups.single.models, hasLength(1));
      expect(catalog.failures.single.id, 'openai');
    });

    test('模型标签与强度标签：宿主没给 name 时退回 id', () {
      final catalog = ModelCatalog.fromJson(<String, Object?>{
        'groups': <Object?>[
          <String, Object?>{
            'id': 'deepseek',
            'name': 'DeepSeek',
            'models': <Object?>[
              <String, Object?>{
                'id': 'deepseek-chat',
                'reasoning': <String, Object?>{
                  'efforts': <Object?>[<String, Object?>{'id': 'high'}],
                },
              },
            ],
          },
        ],
      });
      final model = catalog.groups.single.models.single;
      expect(model.label, 'deepseek-chat');
      expect(model.reasoningEfforts.single.label, 'high');
    });
  });
}
