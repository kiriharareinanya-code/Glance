/// 内置组件的静态描述。
///
/// 取代旧的 plugin.json 清单解析：组件已是编译进核心的 Dart 实现，
/// "描述"也顺势变成常量。settings 的 map 形状与旧 manifest 完全一致
/// （key/type/label/desc/default/min/max/step/options），面板的设置
/// 控件按同样的规则消费。
library;

class BuiltinSpec {
  const BuiltinSpec({
    required this.id,
    required this.name,
    required this.version,
    required this.description,
    required this.icon,
    required this.sizes,
    required this.defaultSize,
    this.settings = const [],
  });

  final String id;
  final String name;
  final String version;
  final String description;

  /// 组件图标：kit.dart iconDataFor 的语义名（'clock'/'sun'/'checklist'…）。
  /// 控制面板用 Icon 渲染——以前存 emoji 字符（'✓'/'🕐'），字形缺失时会
  /// 被字体兜底画成空心方框，看起来就像"正方形图标"。
  final String icon;
  final List<String> sizes;
  final String defaultSize;

  /// 设置项描述，见面板的设置控件渲染
  final List<Map<String, Object?>> settings;

  /// 每个设置项的默认值
  Map<String, Object?> defaultSettings() => {
        for (final f in settings) f['key'] as String: f['default'],
      };
}

const List<BuiltinSpec> kBuiltinSpecs = [
  BuiltinSpec(
    id: 'clock',
    name: '时钟',
    version: '2.0.0',
    description: '显示当前时间与日期',
    icon: 'clock',
    sizes: ['2x2', '3x2', '3x3', '4x2'],
    defaultSize: '2x2',
    settings: [
      {'key': 'seconds', 'type': 'boolean', 'label': '显示秒', 'default': false},
      {'key': 'hour24', 'type': 'boolean', 'label': '24 小时制', 'default': true},
    ],
  ),
  BuiltinSpec(
    id: 'weather',
    name: '天气',
    version: '2.0.0',
    description: '实时天气与未来 5 日预报',
    icon: 'sun',
    sizes: ['3x2', '3x3', '4x2', '4x3'],
    defaultSize: '3x2',
    settings: [
      {
        'key': 'city',
        'type': 'text',
        'label': '城市',
        'desc': '留空将按 IP 自动定位；请填写城市简称（不含省市区后缀）',
        'default': ''
      },
      {
        'key': 'refreshMin',
        'type': 'number',
        'label': '刷新间隔（分钟）',
        'min': 5,
        'max': 180,
        'step': 5,
        'default': 30
      },
      {
        'key': 'flipAuto',
        'type': 'boolean',
        'label': '自动切换视图',
        'desc': '每 30 秒在实况与逐时预报间切换，关闭后可点击手动切换',
        'default': true
      },
    ],
  ),
  BuiltinSpec(
    id: 'todo',
    name: '待办',
    version: '2.0.0',
    description: '本地轻量待办清单',
    icon: 'checklist',
    sizes: ['2x3', '3x3', '3x4', '4x4'],
    defaultSize: '2x3',
    settings: [
      {'key': 'hideDone', 'type': 'boolean', 'label': '隐藏已完成项', 'default': false},
    ],
  ),
  BuiltinSpec(
    id: 'calendar',
    name: '日历',
    version: '3.0.0',
    description: '月历视图，支持农历、节气与节假日',
    icon: 'calendar',
    sizes: ['3x3', '4x3', '4x4', '5x4', '5x5'],
    defaultSize: '4x4',
    settings: [
      {'key': 'lunar', 'type': 'boolean', 'label': '显示农历', 'default': true},
      {
        'key': 'festival',
        'type': 'boolean',
        'label': '显示节假日与节气',
        'desc': '优先于农历日期位置显示',
        'default': true
      },
      {'key': 'mondayFirst', 'type': 'boolean', 'label': '从周一开始', 'default': true},
    ],
  ),
  BuiltinSpec(
    id: 'lyrics',
    name: '歌词',
    version: '1.0.0',
    description: '同步系统媒体播放状态，显示封面、进度与滚动歌词',
    icon: 'music',
    sizes: ['4x2', '5x2', '6x2', '5x3', '6x3', '6x4', '7x4', '8x4'],
    defaultSize: '5x3',
    settings: [
      {
        'key': 'source',
        'type': 'select',
        'label': '歌词来源',
        'desc': '自动模式并行聚合网易云、QQ 音乐与酷狗候选，未命中时回退至 LRCLIB',
        'options': [
          {'value': 'auto', 'label': '自动（多源聚合）'},
          {'value': 'netease', 'label': '网易云音乐'},
          {'value': 'qq', 'label': 'QQ 音乐'},
          {'value': 'kugou', 'label': '酷狗音乐'},
          {'value': 'lrclib', 'label': 'LRCLIB'},
        ],
        'default': 'auto'
      },
      {
        'key': 'trans',
        'type': 'boolean',
        'label': '显示翻译',
        'desc': '在歌词支持译文时显示所有语种的中文翻译',
        'default': false
      },
      {
        'key': 'transEn',
        'type': 'boolean',
        'label': '英文翻译',
        'desc': '英文歌词在当前行下方显示中文译文',
        'default': false
      },
      {
        'key': 'transJa',
        'type': 'boolean',
        'label': '日文翻译',
        'desc': '日文歌词在当前行下方显示中文译文',
        'default': false
      },
      {
        'key': 'romaji',
        'type': 'boolean',
        'label': '罗马音',
        'desc': '在歌词支持罗马音时于当前行下方显示注音',
        'default': false
      },
      {
        'key': 'credits',
        'type': 'boolean',
        'label': '显示制作信息',
        'desc': '显示歌词开头的作词、作曲、编曲等制作人员行',
        'default': false
      },
    ],
  ),
  BuiltinSpec(
    id: 'perf',
    name: '性能',
    version: '1.0.0',
    description: '实时监视 CPU、内存、GPU、磁盘占用与网络速率',
    icon: 'speed',
    sizes: ['2x2', '3x2', '4x2', '3x3'],
    defaultSize: '3x2',
    settings: [
      {
        'key': 'net',
        'type': 'boolean',
        'label': '显示网速',
        'desc': '关闭后底部隐藏网速栏，为仪表盘留出更大显示空间',
        'default': true
      },
    ],
  ),
  BuiltinSpec(
    id: 'countdown',
    name: '倒数日',
    version: '1.0.0',
    description: '重要日子倒计时与纪念日正计时，支持每年重复',
    icon: 'event',
    sizes: ['2x2', '3x2', '4x2', '3x3'],
    defaultSize: '2x2',
    settings: [
      {'key': 'title', 'type': 'text', 'label': '事件名称', 'default': '新年'},
      {
        'key': 'date',
        'type': 'text',
        'label': '目标日期',
        'desc': '格式为 YYYY-MM-DD（例如 2027-01-01）',
        'default': '2027-01-01',
      },
      {
        'key': 'mode',
        'type': 'select',
        'label': '计时模式',
        'options': [
          {'value': 'countdown', 'label': '倒数日（距目标天数）'},
          {'value': 'anniversary', 'label': '纪念日（累计天数）'},
        ],
        'default': 'countdown',
      },
      {
        'key': 'annualRepeat',
        'type': 'boolean',
        'label': '每年重复',
        'desc': '开启后倒数日自动滚动到下一年，纪念日额外显示距下个周年天数',
        'default': false,
      },
    ],
  ),
  BuiltinSpec(
    id: 'pomodoro',
    name: '番茄钟',
    version: '1.0.0',
    description: '专注与休息循环计时，记录每日完成番茄数',
    icon: 'timer',
    sizes: ['2x2', '3x2', '4x2', '3x3'],
    defaultSize: '3x2',
    settings: [
      {
        'key': 'focusMin',
        'type': 'number',
        'label': '专注时长（分钟）',
        'min': 5,
        'max': 90,
        'step': 5,
        'default': 25,
      },
      {
        'key': 'shortBreakMin',
        'type': 'number',
        'label': '短休息（分钟）',
        'min': 1,
        'max': 30,
        'step': 1,
        'default': 5,
      },
      {
        'key': 'longBreakMin',
        'type': 'number',
        'label': '长休息（分钟）',
        'min': 5,
        'max': 45,
        'step': 5,
        'default': 15,
      },
    ],
  ),
];

/// 按 id 查找；找不到返回 null（放置过的组件不可能出现这种情况，
/// 除非配置来自更新的版本）
BuiltinSpec? builtinSpecById(String id) {
  for (final s in kBuiltinSpecs) {
    if (s.id == id) return s;
  }
  return null;
}

/// 全部内置组件的描述（面板"组件库"页按 name 排序展示）
List<BuiltinSpec> builtinCatalog() {
  final list = List<BuiltinSpec>.from(kBuiltinSpecs)
    ..sort((a, b) => a.name.compareTo(b.name));
  return list;
}
