/// Explicit desktop choices apply only to a Styles 3 still. Auto keeps the
/// platform policy and does not discover or initialize a local model pack.
enum Styles3Backend { auto, apple, standard, portable }

class Styles3Options {
  final Styles3Backend backend;
  final String modelsDir;
  final String modelProfile;

  const Styles3Options({
    this.backend = Styles3Backend.auto,
    this.modelsDir = '',
    this.modelProfile = 'standard',
  });

  bool get portable => backend == Styles3Backend.portable;

  Styles3Options copyWith({
    Styles3Backend? backend,
    String? modelsDir,
    String? modelProfile,
  }) => Styles3Options(
    backend: backend ?? this.backend,
    modelsDir: modelsDir ?? this.modelsDir,
    modelProfile: modelProfile ?? this.modelProfile,
  );

  factory Styles3Options.fromJson(Map<String, dynamic> json) => Styles3Options(
    backend: Styles3Backend.values.firstWhere(
      (b) => b.name == json['inferenceBackend'],
      orElse: () => Styles3Backend.auto,
    ),
    modelsDir: json['modelsDir'] as String? ?? '',
    modelProfile: json['modelProfile'] as String? ?? 'standard',
  );

  Map<String, String> toJson() => {
    if (backend != Styles3Backend.auto) 'inferenceBackend': backend.name,
    if (modelsDir.isNotEmpty) 'modelsDir': modelsDir,
    if (modelProfile != 'standard') 'modelProfile': modelProfile,
  };

  Map<String, String> get request => {
    if (backend != Styles3Backend.auto) 'inferenceBackend': backend.name,
    if (portable && modelsDir.isNotEmpty) 'modelsDir': modelsDir,
    if (portable) 'modelProfile': modelProfile,
  };

  @override
  bool operator ==(Object other) =>
      other is Styles3Options &&
      other.backend == backend &&
      other.modelsDir == modelsDir &&
      other.modelProfile == modelProfile;

  @override
  int get hashCode => Object.hash(backend, modelsDir, modelProfile);
}
