import 'dart:convert';

typedef Json = Map<String, Object?>;

/// Serialize the recipe as UTF-8 JSON for the method channel. Keep textures and sessions on the native side.
class MavArchive {
  static const crop = [
    [0, 0],
    [1, 1],
  ];

  static String linear(double ev) => jsonEncode({
    'effects': [
      {
        'kind': {
          'exposure': {'_0': ev},
        },
        'isEnable': true,
      },
    ],
    'crop': crop,
    'layers': [],
  });

  static Json image(String id) => {
    'result': {
      '_0': {'stepID': id, 'port': 'output', 'type': 'image'},
    },
  };

  static Json step(String id, Json kind, Json inputs) => {
    'id': id,
    'version': 1,
    'isEnable': true,
    'kind': kind,
    'inputs': inputs,
  };

  /// Both branches share the exposed base. Register the optional Swift operation on the same renderer.
  static String branch({bool addMaskOperation = false}) {
    final effects = [
      step(
        'base',
        {
          'exposure': {'_0': 0.25},
        },
        {
          'input': {'source': {}},
        },
      ),
      step(
        'blur',
        {
          'gaussianBlur': {'radius': 10},
        },
        {'input': image('base')},
      ),
      step(
        'blend',
        {
          'blend': {'mode': 'normal', 'opacity': 0.3},
        },
        {'background': image('base'), 'foreground': image('blur')},
      ),
      if (addMaskOperation)
        step(
          'tone',
          {
            'custom': {
              '_0': 'example.highlightMask',
              '_1': base64Encode(utf8.encode(jsonEncode({'threshold': 0.7}))),
            },
          },
          {'input': image('blend')},
        ),
    ];
    return jsonEncode({
      'schemaVersion': 2,
      'payload': {
        'effects': effects,
        'crop': crop,
        'layers': [],
        'primaryResult': image(addMaskOperation ? 'tone' : 'blend'),
        'outputs': <String, Object?>{},
      },
    });
  }

  /// Preserve unknown versions as raw text for an upgrade. Never rewrite them in an older format.
  static Json read(String archive) {
    final root = jsonDecode(archive) as Json;
    if (root.containsKey('schemaVersion')) {
      if (root['schemaVersion'] != 2 || root['schemaVersion'] is! int) {
        throw const FormatException('Unsupported recipe schema');
      }
      return root['payload'] as Json;
    }
    if (root.containsKey('payload') ||
        root.containsKey('outputs') ||
        root.containsKey('primaryResult')) {
      throw const FormatException('Missing recipe schema');
    }
    return root;
  }
}

void main(List<String> args) {
  final mode = args.isEmpty ? 'branch' : args.first;
  switch (mode) {
    case 'linear':
      print(MavArchive.linear(0.25));
      break;
    case 'branch':
    case 'custom':
      print(MavArchive.branch(addMaskOperation: mode == 'custom'));
      break;
    default:
      throw ArgumentError('Expected linear, branch or custom');
  }
}
