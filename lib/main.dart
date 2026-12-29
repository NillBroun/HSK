import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:archive/archive.dart';
import 'package:audio_session/audio_session.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:home_widget/home_widget.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_background/just_audio_background.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

const String kGithubReleaseBaseUrl =
    'https://github.com/NillBroun/HSK/releases/download/v1.0.0/';

const Color kImperialRed = Color(0xFFB71C1C);
const Color kImperialDeepRed = Color(0xFF7F0000);
const Color kImperialGold = Color(0xFFD4AF37);
const Color kPorcelainWhite = Color(0xFFF9F7F2);
const Color kWarmCream = Color(0xFFF7F2E9);
const Color kNightDark = Color(0xFF121212);
const Color kNightCard = Color(0xFF1E1E1E);

final GlobalKey<NavigatorState> kRootNavigatorKey = GlobalKey<NavigatorState>();

@pragma('vm:entry-point')
Future<void> homeWidgetBackgroundCallback(Uri? uri) async {
  WidgetsFlutterBinding.ensureInitialized();
  if (uri == null) return;
  final prefs = await SharedPreferences.getInstance();
  final action = uri.host;

  if (action == 'speak') {
    final hanzi = prefs.getString('widget_hanzi') ?? '你好';
    final rate = prefs.getDouble('tts_speed') ?? 0.9;
    final gender = prefs.getString('tts_voice_gender') ?? 'female';
    final tts = FlutterTts();
    try {
      await tts.setLanguage('zh-CN');
      await tts.setPitch(gender == 'male' ? 0.78 : 1.05);
      await tts.setSpeechRate((rate * 0.52).clamp(0.25, 0.85));
      await tts.speak(hanzi);
    } catch (_) {}
  } else if (action == 'refresh') {
    await HskHomeWidgetManager.refreshRandomWord(prefs: prefs);
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isAndroid || Platform.isIOS) {
    try {
      await HomeWidget.registerInteractivityCallback(homeWidgetBackgroundCallback);
    } catch (_) {}
    try {
      await JustAudioBackground.init(
        androidNotificationChannelId: 'com.ahm.hsk.channel.audio',
        androidNotificationChannelName: 'HSK Study Audio',
        androidNotificationOngoing: false,
        androidStopForegroundOnPause: true,
        notificationColor: kImperialRed,
        androidShowNotificationBadge: true,
      );
    } catch (_) {}
  }
  runApp(const HskApp());
}

// ============================================================================
// 0. GOOGLE TTS SERVICE, POS COLOR & WIDGET MANAGER (ANDROID + LINUX EDGE-TTS)
// ============================================================================

class TtsService {
  static final TtsService instance = TtsService._();
  TtsService._();

  final FlutterTts _tts = FlutterTts();
  Process? _linuxTtsProc;
  bool _initialized = false;
  double speed = 0.9; // Range: 0.6x to 1.2x
  String voiceGender = 'female'; // 'female' or 'male'

  Future<void> init(
    double initialSpeed, {
    String? gender,
  }) async {
    speed = initialSpeed.clamp(0.6, 1.2);
    try {
      final prefs = await SharedPreferences.getInstance();
      voiceGender = gender ?? (prefs.getString('tts_voice_gender') ?? 'female');
    } catch (_) {
      if (gender != null) voiceGender = gender;
    }

    if (Platform.isLinux) {
      _initialized = true;
      return;
    }

    try {
      await _tts.setLanguage('zh-CN');
      await _tts.setVolume(1.0);
      await _applyVoiceAndPitch();
      await _applyRate();
      _initialized = true;
    } catch (_) {}
  }

  Future<void> _applyVoiceAndPitch() async {
    if (Platform.isLinux) return;
    try {
      final isMale = voiceGender == 'male';
      await _tts.setPitch(isMale ? 0.78 : 1.05);
      final voices = await _tts.getVoices;
      if (voices is List) {
        final zhVoices = voices.where((v) {
          final locale = (v['locale'] ?? '').toString().toLowerCase();
          return locale.contains('zh') || locale.contains('cmn');
        }).toList();

        if (zhVoices.isNotEmpty) {
          dynamic chosen;
          for (final v in zhVoices) {
            final name = (v['name'] ?? '').toString().toLowerCase();
            if (isMale &&
                (name.contains('male') ||
                    name.contains('xdd') ||
                    name.contains('ydf'))) {
              chosen = v;
              break;
            }
            if (!isMale &&
                (name.contains('female') ||
                    name.contains('xdf') ||
                    name.contains('ydd'))) {
              chosen = v;
              break;
            }
          }
          chosen ??=
              isMale && zhVoices.length > 1 ? zhVoices.last : zhVoices.first;
          await _tts.setVoice({
            'name': chosen['name'].toString(),
            'locale': chosen['locale'].toString(),
          });
        }
      }
    } catch (_) {}
  }

  Future<void> _applyRate() async {
    if (Platform.isLinux) return;
    try {
      final mappedRate = (speed * 0.52).clamp(0.25, 0.85);
      await _tts.setSpeechRate(mappedRate);
    } catch (_) {}
  }

  Future<void> setSpeed(double newSpeed) async {
    speed = newSpeed.clamp(0.6, 1.2);
    await _applyRate();
  }

  Future<void> setVoiceGender(String gender) async {
    voiceGender = gender == 'male' ? 'male' : 'female';
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('tts_voice_gender', voiceGender);
    } catch (_) {}
    await _applyVoiceAndPitch();
  }

  Future<void> speak(String text) async {
    final clean = text.trim();
    if (clean.isEmpty) return;
    if (!_initialized) {
      await init(speed);
    }

    if (Platform.isLinux) {
      try {
        _linuxTtsProc?.kill();
        final voice = voiceGender == 'male'
            ? 'zh-CN-YunxiNeural'
            : 'zh-CN-XiaoxiaoNeural';
        final ratePct = ((speed - 1.0) * 100).round().clamp(-40, 30);
        final rateArg = ratePct >= 0 ? '+$ratePct%' : '$ratePct%';
        final tmpFile = '/tmp/hsk_tts.mp3';

        final gen = await Process.run('edge-tts', [
          '--voice',
          voice,
          '--rate=$rateArg',
          '--text',
          clean,
          '--write-media',
          tmpFile,
        ]);

        if (gen.exitCode == 0) {
          _linuxTtsProc = await Process.start('ffplay', [
            '-nodisp',
            '-autoexit',
            '-loglevel',
            'quiet',
            tmpFile,
          ]);
        }
      } catch (_) {}
      return;
    }

    await _tts.stop();
    try {
      await _tts.setLanguage('zh-CN');
      await _applyVoiceAndPitch();
      await _applyRate();
      await _tts.speak(clean);
    } catch (_) {}
  }
}

enum ChinesePosType { verb, noun, pronoun, other }

class PosColorHelper {
  static const Set<String> _pronouns = {
    '我', '你', '您', '他', '她', '它', '我们', '你们', '他们', '她们', '它们',
    '这', '这儿', '这里', '那', '那儿', '那里', '哪', '哪儿', '哪里', '谁',
    '什么', '多少', '几', '怎么', '怎么样', '大家', '自己', '别人', '每',
  };

  static const Set<String> _commonVerbs = {
    '是', '有', '在', '去', '来', '回', '到', '看', '听', '说', '读', '写',
    '吃', '喝', '买', '卖', '开', '关', '坐', '住', '叫', '做', '工作', '学习',
    '学', '教', '问', '回答', '告诉', '给', '找', '用', '想', '要', '会', '能',
    '可以', '喜欢', '爱', '认识', '知道', '觉得', '希望', '帮助', '准备', '开始',
    '结束', '完成', '忘记', '记得', '懂', '明白', '介绍', '欢迎', '谢谢', '对不起',
    '请', '让', '把', '被', '穿', '洗', '睡觉', '起床', '休息', '运动', '跑步',
    '游泳', '踢足球', '打篮球', '跳舞', '唱歌', '旅游', '玩', '笑', '哭', '生气',
    '担心', '害怕', '相信', '同意', '决定', '选择', '解决', '参加', '影响', '提高',
    '发现', '发生', '变化', '发展', '出现', '离开', '进入', '经过', '通过', '遇到',
    '送', '接', '拿', '带', '放', '搬', '换', '借', '还', '花', '检查', '复习',
    '预习', '练习', '考试', '上班', '下班', '上课', '下课', '出差', '结婚', '离婚',
  };

  static ChinesePosType detectPos({
    required String hanzi,
    String posField = '',
    String en = '',
    String tag = '',
  }) {
    final p = posField.toLowerCase().trim();
    final t = tag.toLowerCase().trim();
    final e = en.toLowerCase().trim();

    if (p.contains('pron') || t.contains('pron')) {
      return ChinesePosType.pronoun;
    }
    if (p == 'v' ||
        p.startsWith('v.') ||
        p.contains('verb') ||
        t.contains('verb')) {
      return ChinesePosType.verb;
    }
    if (p == 'n' ||
        p.startsWith('n.') ||
        p.contains('noun') ||
        t.contains('noun')) {
      return ChinesePosType.noun;
    }

    if (_pronouns.contains(hanzi.trim())) {
      return ChinesePosType.pronoun;
    }
    if (_commonVerbs.contains(hanzi.trim()) || e.startsWith('to ')) {
      return ChinesePosType.verb;
    }
    if (hanzi.trim().length >= 2 &&
        !e.startsWith('very') &&
        !e.endsWith('ly')) {
      return ChinesePosType.noun;
    }
    return ChinesePosType.other;
  }

  static Color getHanziColor(
    ChinesePosType type, {
    required bool isDark,
    bool enableHighlight = true,
  }) {
    if (!enableHighlight) {
      return isDark ? Colors.white : Colors.black87;
    }
    switch (type) {
      case ChinesePosType.verb:
        return isDark ? const Color(0xFFFF5252) : kImperialRed;
      case ChinesePosType.pronoun:
        return isDark ? const Color(0xFF69F0AE) : const Color(0xFF2E7D32);
      case ChinesePosType.noun:
        return isDark ? const Color(0xFF64B5F6) : const Color(0xFF1565C0);
      case ChinesePosType.other:
        return isDark ? Colors.white : Colors.black87;
    }
  }

  static String getPosBadgeLabel(ChinesePosType type) {
    switch (type) {
      case ChinesePosType.verb:
        return 'Verb';
      case ChinesePosType.pronoun:
        return 'Pronoun';
      case ChinesePosType.noun:
        return 'Noun';
      case ChinesePosType.other:
        return '';
    }
  }
}

class WidgetTopicOption {
  final String id;
  final String chipLabel;
  final String badgeLabel;
  final bool isCoreHsk;

  const WidgetTopicOption({
    required this.id,
    required this.chipLabel,
    required this.badgeLabel,
    required this.isCoreHsk,
  });
}

class HskHomeWidgetManager {
  static const String favoritesTopicId = 'favorites';
  static const String wordWheelsTopicId = 'word_wheels';

  static const List<String> allLevelIds = [
    'hsk1',
    'hsk2',
    'hsk3',
    'hsk4',
    'hsk5',
    'hsk6',
    wordWheelsTopicId,
  ];

  static const List<WidgetTopicOption> coreHskOptions = [
    WidgetTopicOption(
        id: 'hsk1', chipLabel: 'HSK 1', badgeLabel: 'HSK 1', isCoreHsk: true),
    WidgetTopicOption(
        id: 'hsk2', chipLabel: 'HSK 2', badgeLabel: 'HSK 2', isCoreHsk: true),
    WidgetTopicOption(
        id: 'hsk3', chipLabel: 'HSK 3', badgeLabel: 'HSK 3', isCoreHsk: true),
    WidgetTopicOption(
        id: 'hsk4', chipLabel: 'HSK 4', badgeLabel: 'HSK 4', isCoreHsk: true),
    WidgetTopicOption(
        id: 'hsk5', chipLabel: 'HSK 5', badgeLabel: 'HSK 5', isCoreHsk: true),
    WidgetTopicOption(
        id: 'hsk6', chipLabel: 'HSK 6', badgeLabel: 'HSK 6', isCoreHsk: true),
    WidgetTopicOption(
        id: wordWheelsTopicId,
        chipLabel: 'Word Wheels',
        badgeLabel: 'WHEEL',
        isCoreHsk: true),
  ];

  static String _buildShortBadge(String groupId, String title) {
    final lower = '${groupId}_$title'.toLowerCase();
    if (lower.contains('garment') ||
        lower.contains('textile') ||
        lower.contains('fabric') ||
        lower.contains('sewing') ||
        lower.contains('qc')) {
      return 'GARMENTS';
    }
    if (lower.contains('office') ||
        lower.contains('business') ||
        lower.contains('corporate')) {
      return 'OFFICE';
    }
    if (lower.contains('factory') ||
        lower.contains('machine') ||
        lower.contains('engineering')) {
      return 'FACTORY';
    }
    if (lower.contains('travel') || lower.contains('transport')) {
      return 'TRAVEL';
    }
    if (lower.contains('medical') || lower.contains('hospital')) {
      return 'MEDICAL';
    }
    if (lower.contains('food') || lower.contains('restaurant')) {
      return 'FOOD';
    }
    if (lower.contains('nature') || lower.contains('daily')) {
      return 'DAILY';
    }
    final clean = title.replaceAll(RegExp(r'[^A-Za-z0-9 ]'), '').trim();
    if (clean.isEmpty) return 'WORK';
    final firstWord = clean.split(RegExp(r'\s+')).first.toUpperCase();
    return firstWord.length > 9 ? firstWord.substring(0, 9) : firstWord;
  }

  static Future<Set<String>> getEnabledLevels(
      [SharedPreferences? existingPrefs]) async {
    final prefs = existingPrefs ?? await SharedPreferences.getInstance();
    final saved = prefs.getStringList('widget_enabled_levels');
    if (saved == null) {
      return {'hsk1', 'hsk2'};
    }
    return saved
        .where((id) =>
            id == favoritesTopicId ||
            id == wordWheelsTopicId ||
            allLevelIds.contains(id))
        .toSet();
  }

  static Future<void> setEnabledLevels(Set<String> levels) async {
    final prefs = await SharedPreferences.getInstance();
    final diaryTags = prefs.getStringList('widget_diary_tags') ?? [];
    final safe = (levels.isEmpty && diaryTags.isEmpty) ? {'hsk1'} : levels;
    await prefs.setStringList('widget_enabled_levels', safe.toList());
    await refreshRandomWord(prefs: prefs);
  }

  static List<DialogueLine> _collectAllDialogueLines() {
    final repo = VocabRepository.instance;
    final lines = <DialogueLine>[];
    for (final ch in [
      ...repo.hsk1DialogueChapters,
      ...repo.hsk2DialogueChapters,
      ...repo.hsk3DialogueChapters,
      ...repo.hsk4aDialogueChapters,
      ...repo.hsk4bDialogueChapters,
    ]) {
      for (final lesson in ch.lessons) {
        lines.addAll(lesson.dialogues);
      }
    }
    return lines;
  }

  static Map<String, String> _findRandomDialogueSentence(
    String hanzi,
    List<DialogueLine> allLines,
    math.Random rnd,
  ) {
    final cleanWord = hanzi.trim();
    if (cleanWord.isEmpty || allLines.isEmpty) {
      return {'ex_hanzi': '', 'ex_pinyin': '', 'ex_meaning': ''};
    }

    final matches = allLines.where((l) {
      final h = l.hanzi.trim();
      return h.contains(cleanWord) &&
          h.length > cleanWord.length &&
          h.length <= 42;
    }).toList();

    if (matches.isEmpty) {
      return {'ex_hanzi': '', 'ex_pinyin': '', 'ex_meaning': ''};
    }

    final chosen = matches[rnd.nextInt(matches.length)];
    final meaning =
        chosen.bn.trim().isNotEmpty ? chosen.bn.trim() : chosen.en.trim();

    return {
      'ex_hanzi': chosen.hanzi.trim(),
      'ex_pinyin': chosen.pinyin.trim(),
      'ex_meaning': meaning,
    };
  }

  static Future<void> refreshRandomWord({SharedPreferences? prefs}) async {
    final p = prefs ?? await SharedPreferences.getInstance();
    final enabled = await getEnabledLevels(p);
    await VocabRepository.instance.ensureLoaded();

    final allDialogueLines = _collectAllDialogueLines();
    final rnd = math.Random();
    final List pool = [];
    final Set<String> addedFavHanzi = {};

    final fileMap = {
      'hsk1': ['assets/vocab/hsk1.json'],
      'hsk2': ['assets/vocab/hsk2.json'],
      'hsk3': ['assets/vocab/hsk3.json'],
      'hsk4': ['assets/vocab/hsk4_a.json', 'assets/vocab/hsk4_b.json'],
      'hsk5': ['assets/vocab/hsk5_a.json', 'assets/vocab/hsk5_b.json'],
      'hsk6': ['assets/vocab/hsk6_a.json', 'assets/vocab/hsk6_b.json'],
    };

    if (enabled.contains(favoritesTopicId)) {
      final favKeys = (p.getStringList('fav_words') ?? []).toSet();
      if (favKeys.isNotEmpty) {
        final favHanziTokens = <String>{};
        for (final fk in favKeys) {
          for (final part in fk.split(RegExp(r'[:|_|\-]+'))) {
            final t = part.trim();
            if (t.isNotEmpty) favHanziTokens.add(t);
          }
          favHanziTokens.add(fk.trim());
        }

        bool matchesFav(String groupId, String hanzi) {
          return favKeys.contains(hanzi) ||
              favKeys.contains('$groupId:$hanzi') ||
              favKeys.contains('${groupId}_$hanzi') ||
              favKeys.contains('$groupId::$hanzi') ||
              favHanziTokens.contains(hanzi);
        }

        final repoGroups = [
          ...VocabRepository.instance.bySection('department'),
          ...VocabRepository.instance.bySection('daily_nature'),
        ];
        for (final g in repoGroups) {
          for (final w in g.words) {
            final hanzi = w.hanzi.trim();
            if (hanzi.isEmpty || addedFavHanzi.contains(hanzi)) continue;
            if (!matchesFav(g.id, hanzi)) continue;
            addedFavHanzi.add(hanzi);

            final combinedMeaning = w.pron.trim().isNotEmpty
                ? '${w.bn.trim()} (${w.pron.trim()})'
                : (w.bn.trim().isNotEmpty ? w.bn.trim() : w.en.trim());
            final ex =
                _findRandomDialogueSentence(hanzi, allDialogueLines, rnd);
            pool.add({
              'level': 'FAVORITE',
              'hanzi': hanzi,
              'pinyin': w.pinyin,
              'meaning': combinedMeaning,
              'ex_hanzi': ex['ex_hanzi']!,
              'ex_pinyin': ex['ex_pinyin']!,
              'ex_meaning': ex['ex_meaning']!,
            });
          }
        }

        for (final paths in fileMap.values) {
          for (final assetPath in paths) {
            try {
              final raw = await rootBundle.loadString(assetPath);
              final decoded = jsonDecode(raw) as Map<String, dynamic>;
              final groups = (decoded['groups'] as List<dynamic>? ?? []);
              for (final g in groups) {
                final gm = g as Map<String, dynamic>;
                final grpId = (gm['id'] ?? '').toString();
                final words = (gm['words'] as List<dynamic>? ?? []);
                for (final w in words) {
                  final wm = w as Map<String, dynamic>;
                  final hanzi = (wm['hanzi'] ?? '').toString().trim();
                  if (hanzi.isEmpty || addedFavHanzi.contains(hanzi)) continue;
                  if (!matchesFav(grpId, hanzi)) continue;
                  addedFavHanzi.add(hanzi);

                  final bn = (wm['bn'] ?? '').toString().trim();
                  final pron = (wm['pron'] ?? '').toString().trim();
                  final en = (wm['en'] ?? '').toString().trim();
                  final combinedMeaning = pron.isNotEmpty
                      ? '$bn ($pron)'
                      : (bn.isNotEmpty ? bn : en);
                  final ex =
                      _findRandomDialogueSentence(hanzi, allDialogueLines, rnd);

                  pool.add({
                    'level': 'FAVORITE',
                    'hanzi': hanzi,
                    'pinyin': (wm['pinyin'] ?? '').toString(),
                    'meaning': combinedMeaning,
                    'ex_hanzi': ex['ex_hanzi']!,
                    'ex_pinyin': ex['ex_pinyin']!,
                    'ex_meaning': ex['ex_meaning']!,
                  });
                }
              }
            } catch (_) {}
          }
        }
      }
    }

    final widgetDiaryTags =
        (p.getStringList('widget_diary_tags') ?? []).toSet();
    if (widgetDiaryTags.isNotEmpty) {
      final extraGroups = [
        ...VocabRepository.instance.bySection('department'),
        ...VocabRepository.instance.bySection('daily_nature'),
      ];
      for (final g in extraGroups) {
        for (final w in g.words) {
          if (!widgetDiaryTags.contains(w.tag.trim())) continue;
          final hanzi = w.hanzi.trim();
          if (hanzi.isEmpty) continue;
          final badge = _buildShortBadge(g.id, w.tag);
          final combinedMeaning = w.pron.trim().isNotEmpty
              ? '${w.bn.trim()} (${w.pron.trim()})'
              : (w.bn.trim().isNotEmpty ? w.bn.trim() : w.en.trim());
          final ex = _findRandomDialogueSentence(hanzi, allDialogueLines, rnd);
          pool.add({
            'level': badge,
            'hanzi': hanzi,
            'pinyin': w.pinyin,
            'meaning': combinedMeaning,
            'ex_hanzi': ex['ex_hanzi']!,
            'ex_pinyin': ex['ex_pinyin']!,
            'ex_meaning': ex['ex_meaning']!,
          });
        }
      }
    }

    if (enabled.contains(wordWheelsTopicId)) {
      try {
        final raw =
            await rootBundle.loadString('assets/vocab/word_wheels.json');
        final decoded = jsonDecode(raw) as Map<String, dynamic>;
        final categories = (decoded['categories'] as List<dynamic>? ?? []);
        for (final cat in categories) {
          final charts =
              ((cat as Map<String, dynamic>)['charts'] as List<dynamic>? ?? []);
          for (final chart in charts) {
            final cm = chart as Map<String, dynamic>;
            final items = (cm['items'] as List<dynamic>? ?? []);
            for (final item in items) {
              final m = item as Map<String, dynamic>;
              final hanzi = (m['word'] ?? '').toString().trim();
              if (hanzi.isEmpty) continue;
              final pinyin = (m['pinyin'] ?? '').toString().trim();
              final bn = (m['bn'] ?? '').toString().trim();
              final en = (m['en'] ?? '').toString().trim();
              final formula = (m['formula'] ?? '').toString().trim();

              pool.add({
                'level': 'WHEEL',
                'hanzi': hanzi,
                'pinyin': pinyin,
                'meaning': bn.isNotEmpty ? bn : en,
                'ex_hanzi': formula.isNotEmpty ? formula : hanzi,
                'ex_pinyin': '',
                'ex_meaning': en.isNotEmpty ? en : '',
              });
            }
          }
        }
      } catch (_) {}
    }

    for (final key in enabled) {
      if (key == favoritesTopicId || key == wordWheelsTopicId) continue;

      final paths = fileMap[key] ?? [];
      for (final assetPath in paths) {
        try {
          final raw = await rootBundle.loadString(assetPath);
          final decoded = jsonDecode(raw) as Map<String, dynamic>;
          final groups = (decoded['groups'] as List<dynamic>? ?? []);
          for (final g in groups) {
            final words =
                ((g as Map<String, dynamic>)['words'] as List<dynamic>? ?? []);
            for (final w in words) {
              final wm = w as Map<String, dynamic>;
              final hanzi = (wm['hanzi'] ?? '').toString().trim();
              if (hanzi.isEmpty) continue;
              final bn = (wm['bn'] ?? '').toString().trim();
              final pron = (wm['pron'] ?? '').toString().trim();
              final en = (wm['en'] ?? '').toString().trim();
              final combinedMeaning = pron.isNotEmpty
                  ? '$bn ($pron)'
                  : (bn.isNotEmpty ? bn : en);
              final ex =
                  _findRandomDialogueSentence(hanzi, allDialogueLines, rnd);

              pool.add({
                'level': key.toUpperCase().replaceFirst('HSK', 'HSK '),
                'hanzi': hanzi,
                'pinyin': (wm['pinyin'] ?? '').toString(),
                'meaning': combinedMeaning,
                'ex_hanzi': ex['ex_hanzi']!,
                'ex_pinyin': ex['ex_pinyin']!,
                'ex_meaning': ex['ex_meaning']!,
              });
            }
          }
        } catch (_) {}
      }
    }

    Map<String, String> picked = {
      'level': 'HSK 1',
      'hanzi': '学习',
      'pinyin': 'xuéxí',
      'meaning': 'পড়াশোনা করা / শেখা (শুয়ে-শি)',
      'ex_hanzi': '我喜欢学习汉语。',
      'ex_pinyin': 'Wǒ xǐhuān xuéxí Hànyǔ.',
      'ex_meaning': 'আমি চাইনিজ ভাষা শিখতে পছন্দ করি।',
    };

    if (pool.isNotEmpty) {
      final item = pool[rnd.nextInt(pool.length)];
      picked = {
        'level': item['level'] ?? 'HSK 1',
        'hanzi': item['hanzi'] ?? '学习',
        'pinyin': item['pinyin'] ?? 'xuéxí',
        'meaning': item['meaning'] ?? '',
        'ex_hanzi': item['ex_hanzi'] ?? '',
        'ex_pinyin': item['ex_pinyin'] ?? '',
        'ex_meaning': item['ex_meaning'] ?? '',
      };
    }

    await p.setString('widget_level', picked['level']!);
    await p.setString('widget_hanzi', picked['hanzi']!);
    await p.setString('widget_pinyin', picked['pinyin']!);
    await p.setString('widget_meaning', picked['meaning']!);
    await p.setString('widget_ex_hanzi', picked['ex_hanzi']!);
    await p.setString('widget_ex_pinyin', picked['ex_pinyin']!);
    await p.setString('widget_ex_meaning', picked['ex_meaning']!);
    await p.setString('widget_word_pool_json', jsonEncode(pool));

    if (Platform.isAndroid || Platform.isIOS) {
      try {
        await HomeWidget.saveWidgetData('widget_level', picked['level']!);
        await HomeWidget.saveWidgetData('widget_hanzi', picked['hanzi']!);
        await HomeWidget.saveWidgetData('widget_pinyin', picked['pinyin']!);
        await HomeWidget.saveWidgetData('widget_meaning', picked['meaning']!);
        await HomeWidget.saveWidgetData('widget_ex_hanzi', picked['ex_hanzi']!);
        await HomeWidget.saveWidgetData('widget_ex_pinyin', picked['ex_pinyin']!);
        await HomeWidget.saveWidgetData(
            'widget_ex_meaning', picked['ex_meaning']!);
        await HomeWidget.updateWidget(
          name: 'HskWidgetProvider',
          androidName: 'HskWidgetProvider',
        );
      } catch (_) {}
    }
  }
}

// ============================================================================
// 1. DATA MODELS
// ============================================================================

class VocabWord {
  final String hanzi;
  final String pinyin;
  final String en;
  final String bn;
  final String pron;
  final String tag;
  final String pos;
  final String groupId;
  final String groupTitle;

  const VocabWord({
    required this.hanzi,
    required this.pinyin,
    required this.en,
    required this.bn,
    required this.pron,
    required this.tag,
    this.pos = '',
    required this.groupId,
    required this.groupTitle,
  });

  String get uniqueKey => '$groupId::$hanzi::$pinyin';

  bool get isHsk1To3 =>
      groupId.startsWith('hsk1') ||
      groupId.startsWith('hsk2') ||
      groupId.startsWith('hsk3');

  ChinesePosType get posType => PosColorHelper.detectPos(
        hanzi: hanzi,
        posField: pos,
        en: en,
        tag: tag,
      );

  factory VocabWord.fromJson(
    Map<String, dynamic> json,
    String groupId,
    String groupTitle,
  ) {
    return VocabWord(
      hanzi: (json['hanzi'] ?? '').toString(),
      pinyin: (json['pinyin'] ?? '').toString(),
      en: (json['en'] ?? '').toString(),
      bn: (json['bn'] ?? '').toString(),
      pron: (json['pron'] ?? '').toString(),
      tag: (json['tag'] ?? 'All').toString(),
      pos: (json['pos'] ?? json['partOfSpeech'] ?? '').toString(),
      groupId: groupId,
      groupTitle: groupTitle,
    );
  }
}

class VocabGroup {
  final String id;
  final String section;
  final String title;
  final String subtitle;
  final List<VocabWord> words;

  const VocabGroup({
    required this.id,
    required this.section,
    required this.title,
    required this.subtitle,
    required this.words,
  });

  List<String> get tags {
    final ordered = <String>[];
    final extra = <String>[];
    for (final w in words) {
      if (w.tag.isEmpty) continue;
      if (w.tag.toLowerCase().contains('extra')) {
        if (!extra.contains(w.tag)) extra.add(w.tag);
      } else {
        if (!ordered.contains(w.tag)) ordered.add(w.tag);
      }
    }
    return ['All', ...ordered, ...extra];
  }
}

class PinnedVocabSlice {
  final String pinKey;
  final String groupId;
  final String tag;
  final String displayTitle;
  final VocabGroup group;
  final List<VocabWord> words;

  const PinnedVocabSlice({
    required this.pinKey,
    required this.groupId,
    required this.tag,
    required this.displayTitle,
    required this.group,
    required this.words,
  });
}

class DialogueNewWord {
  final String hanzi;
  final String pinyin;
  final String pron;
  final String bn;
  final String en;
  final String pos;

  const DialogueNewWord({
    required this.hanzi,
    required this.pinyin,
    required this.pron,
    required this.bn,
    this.en = '',
    this.pos = '',
  });

  ChinesePosType get posType => PosColorHelper.detectPos(
        hanzi: hanzi,
        posField: pos,
        en: en,
      );

  factory DialogueNewWord.fromJson(Map<String, dynamic> json) {
    return DialogueNewWord(
      hanzi: (json['hanzi'] ?? '').toString(),
      pinyin: (json['pinyin'] ?? '').toString(),
      pron: (json['pron'] ?? '').toString(),
      bn: (json['bn'] ?? '').toString(),
      en: (json['en'] ?? '').toString(),
      pos: (json['pos'] ?? json['partOfSpeech'] ?? '').toString(),
    );
  }
}

class DialogueLine {
  final String speaker;
  final String hanzi;
  final String pinyin;
  final String pron;
  final String bn;
  final String en;
  final String wordByWord;

  const DialogueLine({
    required this.speaker,
    required this.hanzi,
    required this.pinyin,
    required this.pron,
    required this.bn,
    this.en = '',
    this.wordByWord = '',
  });

  factory DialogueLine.fromJson(Map<String, dynamic> json) {
    return DialogueLine(
      speaker: (json['speaker'] ?? '').toString(),
      hanzi: (json['hanzi'] ?? '').toString(),
      pinyin: (json['pinyin'] ?? '').toString(),
      pron: (json['pron'] ?? '').toString(),
      bn: (json['bn'] ?? '').toString(),
      en: (json['en'] ?? '').toString(),
      wordByWord: (json['wordByWord'] ?? '').toString(),
    );
  }
}

class DialogueLesson {
  final String lessonTitle;
  final List<DialogueNewWord> newWords;
  final List<DialogueLine> dialogues;

  const DialogueLesson({
    required this.lessonTitle,
    required this.newWords,
    required this.dialogues,
  });

  factory DialogueLesson.fromJson(Map<String, dynamic> json) {
    final code = (json['lessonCode'] ?? '').toString().trim();
    final rawTitle =
        (json['lessonTitle'] ?? json['title'] ?? '').toString().trim();
    final combinedTitle =
        code.isNotEmpty && rawTitle.isNotEmpty ? '$code • $rawTitle' : rawTitle;

    final rawLines =
        (json['dialogues'] ?? json['lines']) as List<dynamic>? ?? [];

    return DialogueLesson(
      lessonTitle: combinedTitle,
      newWords: (json['newWords'] as List<dynamic>? ?? [])
          .map((e) => DialogueNewWord.fromJson(e as Map<String, dynamic>))
          .toList(),
      dialogues: rawLines
          .map((e) => DialogueLine.fromJson(e as Map<String, dynamic>))
          .toList(),
    );
  }
}

class DialogueChapter {
  final int chapter;
  final String title;
  final String subtitle;
  final List<DialogueLesson> lessons;

  const DialogueChapter({
    required this.chapter,
    required this.title,
    required this.subtitle,
    required this.lessons,
  });

  factory DialogueChapter.fromJson(Map<String, dynamic> json) {
    final rawSub = (json['subtitle'] ?? '').toString().trim();
    final pinyin = (json['pinyin'] ?? '').toString().trim();
    final pron = (json['pron'] ?? '').toString().trim();
    final bn = (json['bn'] ?? '').toString().trim();
    final en = (json['en'] ?? '').toString().trim();

    String computedSubtitle = rawSub;
    if (computedSubtitle.isEmpty) {
      final parts = <String>[];
      if (pinyin.isNotEmpty) {
        parts.add(pron.isNotEmpty ? '$pinyin ($pron)' : pinyin);
      }
      if (bn.isNotEmpty) parts.add(bn);
      if (en.isNotEmpty) parts.add(en);
      computedSubtitle = parts.join('\n');
    }

    return DialogueChapter(
      chapter: (json['chapter'] is int)
          ? json['chapter'] as int
          : int.tryParse((json['chapter'] ?? '1').toString()) ?? 1,
      title: (json['title'] ?? '').toString(),
      subtitle: computedSubtitle,
      lessons: (json['lessons'] as List<dynamic>? ?? [])
          .map((e) => DialogueLesson.fromJson(e as Map<String, dynamic>))
          .toList(),
    );
  }
}

class PinyinToneInfo {
  final String tone;
  final String mark;
  final String example;
  final String bnMeaning;
  final String pitch;

  const PinyinToneInfo({
    required this.tone,
    required this.mark,
    required this.example,
    required this.bnMeaning,
    required this.pitch,
  });

  factory PinyinToneInfo.fromJson(Map<String, dynamic> json) {
    return PinyinToneInfo(
      tone: (json['tone'] ?? '').toString(),
      mark: (json['mark'] ?? '').toString(),
      example: (json['example'] ?? '').toString(),
      bnMeaning: (json['bnMeaning'] ?? '').toString(),
      pitch: (json['pitch'] ?? '').toString(),
    );
  }
}

class PinyinElementInfo {
  final String code;
  final String bnPron;
  final String detail;

  const PinyinElementInfo({
    required this.code,
    required this.bnPron,
    required this.detail,
  });

  factory PinyinElementInfo.fromJson(Map<String, dynamic> json) {
    return PinyinElementInfo(
      code: (json['code'] ?? '').toString(),
      bnPron: (json['bnPron'] ?? '').toString(),
      detail: (json['tip'] ?? json['example'] ?? '').toString(),
    );
  }
}

class PinyinSyllableItem {
  final String finalCode;
  final String pinyin;
  final String bnPron;

  const PinyinSyllableItem({
    required this.finalCode,
    required this.pinyin,
    required this.bnPron,
  });

  factory PinyinSyllableItem.fromJson(Map<String, dynamic> json) {
    return PinyinSyllableItem(
      finalCode: (json['final'] ?? '').toString(),
      pinyin: (json['pinyin'] ?? '').toString(),
      bnPron: (json['bnPron'] ?? '').toString(),
    );
  }
}

class PinyinCombinationGroup {
  final String initial;
  final String initialBn;
  final List<PinyinSyllableItem> syllables;

  const PinyinCombinationGroup({
    required this.initial,
    required this.initialBn,
    required this.syllables,
  });

  factory PinyinCombinationGroup.fromJson(Map<String, dynamic> json) {
    return PinyinCombinationGroup(
      initial: (json['initial'] ?? '').toString(),
      initialBn: (json['initialBn'] ?? '').toString(),
      syllables: (json['syllables'] as List<dynamic>? ?? [])
          .map((e) => PinyinSyllableItem.fromJson(e as Map<String, dynamic>))
          .toList(),
    );
  }
}

class PinyinRuleItem {
  final String title;
  final String detail;

  const PinyinRuleItem({required this.title, required this.detail});

  factory PinyinRuleItem.fromJson(Map<String, dynamic> json) {
    return PinyinRuleItem(
      title: (json['title'] ?? '').toString(),
      detail: (json['detail'] ?? '').toString(),
    );
  }
}

class PinyinChartData {
  final String title;
  final String subtitle;
  final List<PinyinToneInfo> tones;
  final List<PinyinElementInfo> initials;
  final List<PinyinElementInfo> finals;
  final List<PinyinCombinationGroup> combinations;
  final List<PinyinRuleItem> rules;

  const PinyinChartData({
    required this.title,
    required this.subtitle,
    required this.tones,
    required this.initials,
    required this.finals,
    required this.combinations,
    required this.rules,
  });

  factory PinyinChartData.fromJson(Map<String, dynamic> json) {
    return PinyinChartData(
      title: (json['title'] ?? 'Pinyin Chart').toString(),
      subtitle: (json['subtitle'] ?? '').toString(),
      tones: (json['tones'] as List<dynamic>? ?? [])
          .map((e) => PinyinToneInfo.fromJson(e as Map<String, dynamic>))
          .toList(),
      initials: (json['initials'] as List<dynamic>? ?? [])
          .map((e) => PinyinElementInfo.fromJson(e as Map<String, dynamic>))
          .toList(),
      finals: (json['finals'] as List<dynamic>? ?? [])
          .map((e) => PinyinElementInfo.fromJson(e as Map<String, dynamic>))
          .toList(),
      combinations: (json['combinations'] as List<dynamic>? ?? [])
          .map(
              (e) => PinyinCombinationGroup.fromJson(e as Map<String, dynamic>))
          .toList(),
      rules: (json['rules'] as List<dynamic>? ?? [])
          .map((e) => PinyinRuleItem.fromJson(e as Map<String, dynamic>))
          .toList(),
    );
  }
}

// --- PINYIN TONES & PITCH MASTERY MODELS ---

class ToneExampleItem {
  final String hanzi;
  final String pinyin;
  final String pron;
  final String bn;
  final String en;

  const ToneExampleItem({
    required this.hanzi,
    required this.pinyin,
    required this.pron,
    required this.bn,
    required this.en,
  });

  factory ToneExampleItem.fromJson(Map<String, dynamic> json) {
    return ToneExampleItem(
      hanzi: (json['hanzi'] ?? '').toString(),
      pinyin: (json['pinyin'] ?? '').toString(),
      pron: (json['pron'] ?? '').toString(),
      bn: (json['bn'] ?? '').toString(),
      en: (json['en'] ?? '').toString(),
    );
  }
}

class PitchChartToneItem {
  final int tone;
  final String name;
  final String bnName;
  final String mark;
  final String pitchContour;
  final String description;
  final List<ToneExampleItem> examples;

  const PitchChartToneItem({
    required this.tone,
    required this.name,
    required this.bnName,
    required this.mark,
    required this.pitchContour,
    required this.description,
    required this.examples,
  });

  factory PitchChartToneItem.fromJson(Map<String, dynamic> json) {
    return PitchChartToneItem(
      tone: (json['tone'] is int)
          ? json['tone'] as int
          : int.tryParse((json['tone'] ?? '0').toString()) ?? 0,
      name: (json['name'] ?? '').toString(),
      bnName: (json['bnName'] ?? '').toString(),
      mark: (json['mark'] ?? '').toString(),
      pitchContour: (json['pitchContour'] ?? '').toString(),
      description: (json['description'] ?? '').toString(),
      examples: (json['examples'] as List<dynamic>? ?? [])
          .map((e) => ToneExampleItem.fromJson(e as Map<String, dynamic>))
          .toList(),
    );
  }
}

class ToneSandhiExample {
  final String hanzi;
  final String writtenPinyin;
  final String spokenPinyin;
  final String pron;
  final String bn;
  final String en;

  const ToneSandhiExample({
    required this.hanzi,
    required this.writtenPinyin,
    required this.spokenPinyin,
    required this.pron,
    required this.bn,
    required this.en,
  });

  factory ToneSandhiExample.fromJson(Map<String, dynamic> json) {
    return ToneSandhiExample(
      hanzi: (json['hanzi'] ?? '').toString(),
      writtenPinyin: (json['writtenPinyin'] ?? '').toString(),
      spokenPinyin: (json['spokenPinyin'] ?? '').toString(),
      pron: (json['pron'] ?? '').toString(),
      bn: (json['bn'] ?? '').toString(),
      en: (json['en'] ?? '').toString(),
    );
  }
}

class ToneSandhiRuleItem {
  final String id;
  final String title;
  final String rule;
  final List<ToneSandhiExample> examples;

  const ToneSandhiRuleItem({
    required this.id,
    required this.title,
    required this.rule,
    required this.examples,
  });

  factory ToneSandhiRuleItem.fromJson(Map<String, dynamic> json) {
    return ToneSandhiRuleItem(
      id: (json['id'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      rule: (json['rule'] ?? '').toString(),
      examples: (json['examples'] as List<dynamic>? ?? [])
          .map((e) => ToneSandhiExample.fromJson(e as Map<String, dynamic>))
          .toList(),
    );
  }
}

class MinimalPairWord {
  final int tone;
  final String hanzi;
  final String pinyin;
  final String bn;
  final String en;

  const MinimalPairWord({
    required this.tone,
    required this.hanzi,
    required this.pinyin,
    required this.bn,
    required this.en,
  });

  factory MinimalPairWord.fromJson(Map<String, dynamic> json) {
    return MinimalPairWord(
      tone: (json['tone'] is int)
          ? json['tone'] as int
          : int.tryParse((json['tone'] ?? '1').toString()) ?? 1,
      hanzi: (json['hanzi'] ?? '').toString(),
      pinyin: (json['pinyin'] ?? '').toString(),
      bn: (json['bn'] ?? '').toString(),
      en: (json['en'] ?? '').toString(),
    );
  }
}

class MinimalPairGroup {
  final String base;
  final String pron;
  final List<MinimalPairWord> items;

  const MinimalPairGroup({
    required this.base,
    required this.pron,
    required this.items,
  });

  factory MinimalPairGroup.fromJson(Map<String, dynamic> json) {
    return MinimalPairGroup(
      base: (json['base'] ?? '').toString(),
      pron: (json['pron'] ?? '').toString(),
      items: (json['items'] as List<dynamic>? ?? [])
          .map((e) => MinimalPairWord.fromJson(e as Map<String, dynamic>))
          .toList(),
    );
  }
}

class ToneQuizQuestion {
  final int id;
  final String hanzi;
  final String pinyin;
  final String pron;
  final String tone;
  final String bn;
  final String en;
  final List<String> options;

  const ToneQuizQuestion({
    required this.id,
    required this.hanzi,
    required this.pinyin,
    required this.pron,
    required this.tone,
    required this.bn,
    required this.en,
    required this.options,
  });

  factory ToneQuizQuestion.fromJson(Map<String, dynamic> json) {
    return ToneQuizQuestion(
      id: (json['id'] is int)
          ? json['id'] as int
          : int.tryParse((json['id'] ?? '1').toString()) ?? 1,
      hanzi: (json['hanzi'] ?? '').toString(),
      pinyin: (json['pinyin'] ?? '').toString(),
      pron: (json['pron'] ?? '').toString(),
      tone: (json['tone'] ?? '').toString(),
      bn: (json['bn'] ?? '').toString(),
      en: (json['en'] ?? '').toString(),
      options: (json['options'] as List<dynamic>? ?? [])
          .map((e) => e.toString())
          .toList(),
    );
  }
}

class PinyinTonesMasteryData {
  final String title;
  final String bnTitle;
  final List<PitchChartToneItem> pitchChart;
  final List<ToneSandhiRuleItem> toneSandhi;
  final List<ToneQuizQuestion> toneQuiz;
  final List<MinimalPairGroup> minimalPairs;

  const PinyinTonesMasteryData({
    required this.title,
    required this.bnTitle,
    required this.pitchChart,
    required this.toneSandhi,
    required this.toneQuiz,
    required this.minimalPairs,
  });

  factory PinyinTonesMasteryData.fromJson(Map<String, dynamic> json) {
    return PinyinTonesMasteryData(
      title: (json['title'] ?? 'Pinyin Tones & Pitch Mastery').toString(),
      bnTitle: (json['bnTitle'] ?? 'পিনইন টোন ও পিচ মাস্টারি').toString(),
      pitchChart: (json['pitchChart'] as List<dynamic>? ?? [])
          .map((e) => PitchChartToneItem.fromJson(e as Map<String, dynamic>))
          .toList(),
      toneSandhi: (json['toneSandhi'] as List<dynamic>? ?? [])
          .map((e) => ToneSandhiRuleItem.fromJson(e as Map<String, dynamic>))
          .toList(),
      toneQuiz: (json['toneQuiz'] as List<dynamic>? ?? [])
          .map((e) => ToneQuizQuestion.fromJson(e as Map<String, dynamic>))
          .toList(),
      minimalPairs: (json['minimalPairs'] as List<dynamic>? ?? [])
          .map((e) => MinimalPairGroup.fromJson(e as Map<String, dynamic>))
          .toList(),
    );
  }
}

class HanziCourseChar {
  final String char;
  final String pinyin;
  final String pron;
  final String bn;
  final int strokes;
  final String ruleTip;
  final List<String> steps;

  const HanziCourseChar({
    required this.char,
    required this.pinyin,
    required this.pron,
    required this.bn,
    required this.strokes,
    required this.ruleTip,
    required this.steps,
  });

  factory HanziCourseChar.fromJson(Map<String, dynamic> json) {
    return HanziCourseChar(
      char: (json['char'] ?? '一').toString(),
      pinyin: (json['pinyin'] ?? '').toString(),
      pron: (json['pron'] ?? '').toString(),
      bn: (json['bn'] ?? '').toString(),
      strokes: (json['strokes'] is int)
          ? json['strokes'] as int
          : int.tryParse((json['strokes'] ?? '1').toString()) ?? 1,
      ruleTip: (json['ruleTip'] ?? '').toString(),
      steps: (json['steps'] as List<dynamic>? ?? [])
          .map((e) => e.toString())
          .toList(),
    );
  }
}

class HanziCourseChapter {
  final String title;
  final String subtitle;
  final List<HanziCourseChar> characters;

  const HanziCourseChapter({
    required this.title,
    required this.subtitle,
    required this.characters,
  });

  factory HanziCourseChapter.fromJson(Map<String, dynamic> json) {
    final rawChars = (json['characters'] as List<dynamic>? ?? []);
    return HanziCourseChapter(
      title: (json['title'] ?? '').toString(),
      subtitle: (json['subtitle'] ?? '').toString(),
      characters: rawChars
          .map((e) => HanziCourseChar.fromJson(e as Map<String, dynamic>))
          .toList(),
    );
  }
}

class UserNote {
  final String title;
  final String body;

  const UserNote({required this.title, required this.body});

  Map<String, String> toJson() => {'title': title, 'body': body};

  factory UserNote.fromJson(Map<String, dynamic> json) {
    return UserNote(
      title: (json['title'] ?? '').toString(),
      body: (json['body'] ?? '').toString(),
    );
  }
}

class ImportedPdfItem {
  final String name;
  final String path;

  const ImportedPdfItem({required this.name, required this.path});

  Map<String, String> toJson() => {'name': name, 'path': path};

  factory ImportedPdfItem.fromJson(Map<String, dynamic> json) {
    return ImportedPdfItem(
      name: (json['name'] ?? 'Document.pdf').toString(),
      path: (json['path'] ?? '').toString(),
    );
  }
}

class HskCourseItem {
  final String id;
  final String title;
  final String partLabel;
  final String subtitle;
  final List<String> pdfCandidates;
  final List<String> audioZipCandidates;

  const HskCourseItem({
    required this.id,
    required this.title,
    required this.partLabel,
    required this.subtitle,
    required this.pdfCandidates,
    required this.audioZipCandidates,
  });

  String get primaryPdfName => pdfCandidates.first;
  String get primaryZipName => audioZipCandidates.first;
}

class HskLevelCard {
  final String title;
  final String chineseBadge;
  final String subtitle;
  final List<HskCourseItem> courses;

  const HskLevelCard({
    required this.title,
    required this.chineseBadge,
    required this.subtitle,
    required this.courses,
  });
}

class DownloadTaskStatus {
  final bool isDownloading;
  final double progress;
  final String statusText;

  const DownloadTaskStatus({
    this.isDownloading = false,
    this.progress = 0.0,
    this.statusText = '',
  });
}

const List<HskLevelCard> kHskLevelCards = [
  HskLevelCard(
    title: 'HSK 1',
    chineseBadge: '一级',
    subtitle: 'Beginner',
    courses: [
      HskCourseItem(
        id: 'hsk1',
        title: 'HSK 1',
        partLabel: 'Standard Course (1–15)',
        subtitle: 'Beginner • Lessons 1–15',
        pdfCandidates: ['HSK-1-Textbook.pdf', 'hsk1.pdf'],
        audioZipCandidates: ['hsk1textbookaudios.zip', 'HSK-1-Audio.zip'],
      ),
    ],
  ),
  HskLevelCard(
    title: 'HSK 2',
    chineseBadge: '二级',
    subtitle: 'Elementary',
    courses: [
      HskCourseItem(
        id: 'hsk2',
        title: 'HSK 2',
        partLabel: 'Standard Course (1–15)',
        subtitle: 'Elementary • Lessons 1–15',
        pdfCandidates: ['HSK-2-Textbook.pdf', 'hsk2.pdf'],
        audioZipCandidates: ['hsk2textbookaudios.zip', 'HSK-2-Audio.zip'],
      ),
    ],
  ),
  HskLevelCard(
    title: 'HSK 3',
    chineseBadge: '三级',
    subtitle: 'Intermediate',
    courses: [
      HskCourseItem(
        id: 'hsk3',
        title: 'HSK 3',
        partLabel: 'Standard Course (1–20)',
        subtitle: 'Intermediate • Lessons 1–20',
        pdfCandidates: ['HSK-3-Textbook.pdf', 'hsk3.pdf'],
        audioZipCandidates: ['hsk3textbookaudios.zip', 'HSK-3-Audio.zip'],
      ),
    ],
  ),
  HskLevelCard(
    title: 'HSK 4',
    chineseBadge: '四级',
    subtitle: 'Part A & B',
    courses: [
      HskCourseItem(
        id: 'hsk4a',
        title: 'HSK 4 — Part A',
        partLabel: '上',
        subtitle: 'Upper-Intermediate (上) • Lessons 1–10',
        pdfCandidates: ['HSK-4A-Textbook.pdf', 'HSK-4-Part-A.pdf'],
        audioZipCandidates: ['hsk4Atextbookaudios.zip', 'HSK-4A-Audio.zip'],
      ),
      HskCourseItem(
        id: 'hsk4b',
        title: 'HSK 4 — Part B',
        partLabel: '下',
        subtitle: 'Upper-Intermediate (下) • Lessons 11–20',
        pdfCandidates: ['HSK-4B-Textbook.pdf', 'HSK-4-Part-B.pdf'],
        audioZipCandidates: ['hsk4Btextbookaudios.zip', 'HSK-4B-Audio.zip'],
      ),
    ],
  ),
  HskLevelCard(
    title: 'HSK 5',
    chineseBadge: '五级',
    subtitle: 'Part A & B',
    courses: [
      HskCourseItem(
        id: 'hsk5a',
        title: 'HSK 5 — Part A',
        partLabel: '上',
        subtitle: 'Advanced (上) • Lessons 1–18',
        pdfCandidates: ['HSK-5A-Textbook.pdf', 'HSK-5-Part-A.pdf'],
        audioZipCandidates: ['hsk5Atextbookaudios.zip', 'HSK-5A-Audio.zip'],
      ),
      HskCourseItem(
        id: 'hsk5b',
        title: 'HSK 5 — Part B',
        partLabel: '下',
        subtitle: 'Advanced (下) • Lessons 19–36',
        pdfCandidates: ['HSK-5B-Textbook.pdf', 'HSK-5-Part-B.pdf'],
        audioZipCandidates: ['hsk5Btextbookaudios.zip', 'HSK-5B-Audio.zip'],
      ),
    ],
  ),
  HskLevelCard(
    title: 'HSK 6',
    chineseBadge: '六级',
    subtitle: 'Part A & B',
    courses: [
      HskCourseItem(
        id: 'hsk6a',
        title: 'HSK 6 — Part A',
        partLabel: '上',
        subtitle: 'Mastery (上) • Lessons 1–20',
        pdfCandidates: ['HSK-6A-Textbook.pdf', 'HSK-6-Part-A.pdf'],
        audioZipCandidates: ['hsk6Atextbookaudios.zip', 'HSK-6A-Audio.zip'],
      ),
      HskCourseItem(
        id: 'hsk6b',
        title: 'HSK 6 — Part B',
        partLabel: '下',
        subtitle: 'Mastery (下) • Lessons 21–40',
        pdfCandidates: ['HSK-6B-Textbook.pdf', 'HSK-6-Part-B.pdf'],
        audioZipCandidates: ['hsk6Btextbookaudios.zip', 'HSK-6B-Audio.zip'],
      ),
    ],
  ),
];

List<HskCourseItem> get kAllCourses =>
    kHskLevelCards.expand((level) => level.courses).toList();

class WordWheelItem {
  final String word;
  final String pinyin;
  final String en;
  final String bn;
  final String formula;

  const WordWheelItem({
    required this.word,
    required this.pinyin,
    required this.en,
    required this.bn,
    required this.formula,
  });

  factory WordWheelItem.fromJson(Map<String, dynamic> json) {
    return WordWheelItem(
      word: (json['word'] ?? '').toString(),
      pinyin: (json['pinyin'] ?? '').toString(),
      en: (json['en'] ?? '').toString(),
      bn: (json['bn'] ?? '').toString(),
      formula: (json['formula'] ?? '').toString(),
    );
  }
}

class WordWheelChart {
  final String id;
  final String categoryId;
  final String root;
  final String pinyin;
  final String meaningEn;
  final String meaningBn;
  final List<WordWheelItem> items;

  const WordWheelChart({
    required this.id,
    required this.categoryId,
    required this.root,
    required this.pinyin,
    required this.meaningEn,
    required this.meaningBn,
    required this.items,
  });

  factory WordWheelChart.fromJson(
      Map<String, dynamic> json, String categoryId) {
    return WordWheelChart(
      id: (json['id'] ?? '').toString(),
      categoryId: categoryId,
      root: (json['root'] ?? '').toString(),
      pinyin: (json['pinyin'] ?? '').toString(),
      meaningEn: (json['meaning_en'] ?? '').toString(),
      meaningBn: (json['meaning_bn'] ?? '').toString(),
      items: (json['items'] as List<dynamic>? ?? [])
          .map((e) => WordWheelItem.fromJson(e as Map<String, dynamic>))
          .toList(),
    );
  }
}

class WordWheelCategory {
  final String id;
  final String titleEn;
  final String titleBn;
  final String descriptionBn;
  final List<WordWheelChart> charts;

  const WordWheelCategory({
    required this.id,
    required this.titleEn,
    required this.titleBn,
    required this.descriptionBn,
    required this.charts,
  });

  factory WordWheelCategory.fromJson(Map<String, dynamic> json) {
    final catId = (json['id'] ?? '').toString();
    return WordWheelCategory(
      id: catId,
      titleEn: (json['title_en'] ?? '').toString(),
      titleBn: (json['title_bn'] ?? '').toString(),
      descriptionBn: (json['description_bn'] ?? '').toString(),
      charts: (json['charts'] as List<dynamic>? ?? [])
          .map((e) => WordWheelChart.fromJson(e as Map<String, dynamic>, catId))
          .toList(),
    );
  }
}

// --- NEW: TENSE & GRAMMAR PATTERNS MODELS (HSK 1–4B) ---

class TenseExample {
  final String hanzi;
  final String pinyin;
  final String pron;
  final String bn;
  final String en;

  const TenseExample({
    required this.hanzi,
    required this.pinyin,
    required this.pron,
    required this.bn,
    required this.en,
  });

  factory TenseExample.fromJson(Map<String, dynamic> json) {
    return TenseExample(
      hanzi: (json['hanzi'] ?? '').toString(),
      pinyin: (json['pinyin'] ?? '').toString(),
      pron: (json['pron'] ?? '').toString(),
      bn: (json['bn'] ?? '').toString(),
      en: (json['en'] ?? '').toString(),
    );
  }
}

class TensePatternItem {
  final String id;
  final String pattern;
  final String title;
  final String category;
  final String explanationBn;
  final List<TenseExample> examples;

  const TensePatternItem({
    required this.id,
    required this.pattern,
    required this.title,
    required this.category,
    required this.explanationBn,
    required this.examples,
  });

  factory TensePatternItem.fromJson(Map<String, dynamic> json) {
    return TensePatternItem(
      id: (json['id'] ?? '').toString(),
      pattern: (json['pattern'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      category: (json['category'] ?? 'Structure').toString(),
      explanationBn: (json['explanationBn'] ?? '').toString(),
      examples: (json['examples'] as List<dynamic>? ?? [])
          .map((e) => TenseExample.fromJson(e as Map<String, dynamic>))
          .toList(),
    );
  }
}

// ============================================================================
// 2. PINYIN NORMALIZER & UNIFIED REPOSITORY
// ============================================================================

String stripPinyinTones(String input) {
  const map = {
    'ā': 'a', 'á': 'a', 'ǎ': 'a', 'à': 'a',
    'ē': 'e', 'é': 'e', 'ě': 'e', 'è': 'e',
    'ī': 'i', 'í': 'i', 'ǐ': 'i', 'ì': 'i',
    'ō': 'o', 'ó': 'o', 'ǒ': 'o', 'ò': 'o',
    'ū': 'u', 'ú': 'u', 'ǔ': 'u', 'ù': 'u',
    'ǖ': 'u', 'ǘ': 'u', 'ǚ': 'u', 'ǜ': 'u', 'ü': 'u',
  };
  final sb = StringBuffer();
  for (final ch in input.toLowerCase().split('')) {
    if (ch == ' ' || ch == "'" || ch == '-') continue;
    sb.write(map[ch] ?? ch);
  }
  return sb.toString();
}

class VocabRepository {
  static final VocabRepository instance = VocabRepository._();
  VocabRepository._();

  final List<VocabGroup> groups = [];
  final List<VocabWord> allWords = [];
  final List<HanziCourseChapter> hanziChapters = [];
  final List<HanziCourseChapter> hanziHsk3Chapters = [];
  final List<HanziCourseChapter> hanziHsk4Chapters = [];
  final List<HanziCourseChapter> hanziHsk5Chapters = [];
  final List<HanziCourseChapter> hanziHsk6Chapters = [];
  final List<DialogueChapter> hsk1DialogueChapters = [];
  final List<DialogueChapter> hsk2DialogueChapters = [];
  final List<DialogueChapter> hsk3DialogueChapters = [];
  final List<DialogueChapter> hsk4aDialogueChapters = [];
  final List<DialogueChapter> hsk4bDialogueChapters = [];
  final List<WordWheelCategory> wordWheelCategories = [];
  final Map<String, dynamic> hanziStrokes = {};
  final Map<String, List<TensePatternItem>> tensePatternsByLevel = {};

  // নতুন: ৩০০টি রিয়েল-লাইফ ডায়ালগ ও ১০০টি লিসেনিং প্যারাগ্রাফের ডেটা
  final List hsk2RealLifeDialogues = [];
  final List hsk2ListeningParagraphs = [];

  PinyinChartData? pinyinChart;
  PinyinTonesMasteryData? pinyinTonesMastery;
  bool _loaded = false;

  Future<List<DialogueChapter>> _loadDialogueAsset(String assetPath) async {
    try {
      final raw = await rootBundle.loadString(assetPath);
      final decoded = jsonDecode(raw);
      List<dynamic> rawChapters = [];
      if (decoded is List<dynamic>) {
        rawChapters = decoded;
      } else if (decoded is Map<String, dynamic>) {
        rawChapters = (decoded['chapters'] as List<dynamic>? ?? []);
      }
      return rawChapters
          .map((ch) => DialogueChapter.fromJson(ch as Map<String, dynamic>))
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<List<HanziCourseChapter>> _loadHanziAsset(String assetPath) async {
    try {
      final hanziRaw = await rootBundle.loadString(assetPath);
      final decoded = jsonDecode(hanziRaw) as Map<String, dynamic>;
      final rawChapters = (decoded['chapters'] as List<dynamic>? ?? []);
      return rawChapters
          .map((ch) => HanziCourseChapter.fromJson(ch as Map<String, dynamic>))
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<List> _loadJsonListAsset(String assetPath) async {
    try {
      final raw = await rootBundle.loadString(assetPath);
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded
            .whereType()
            .map((e) => Map<String, dynamic>.from(e))
            .toList();
      } else if (decoded is Map<String, dynamic>) {
        final list = decoded['dialogues'] ??
            decoded['paragraphs'] ??
            decoded['items'] ??
            [];
        if (list is List) {
          return list
              .whereType()
              .map((e) => Map<String, dynamic>.from(e))
              .toList();
        }
      }
    } catch (_) {}
    return [];
  }

  Future<void> ensureLoaded() async {
    if (_loaded) return;
    groups.clear();
    allWords.clear();
    hanziChapters.clear();
    hanziHsk3Chapters.clear();
    hanziHsk4Chapters.clear();
    hanziHsk5Chapters.clear();
    hanziHsk6Chapters.clear();
    hsk1DialogueChapters.clear();
    hsk2DialogueChapters.clear();
    hsk3DialogueChapters.clear();
    hsk4aDialogueChapters.clear();
    hsk4bDialogueChapters.clear();
    wordWheelCategories.clear();
    hanziStrokes.clear();
    tensePatternsByLevel.clear();
    hsk2RealLifeDialogues.clear();
    hsk2ListeningParagraphs.clear();

    const files = [
      ('assets/vocab/hsk1.json', 'hsk'),
      ('assets/vocab/hsk2.json', 'hsk'),
      ('assets/vocab/hsk3.json', 'hsk'),
      ('assets/vocab/hsk4_a.json', 'hsk'),
      ('assets/vocab/hsk4_b.json', 'hsk'),
      ('assets/vocab/hsk5_a.json', 'hsk'),
      ('assets/vocab/hsk5_b.json', 'hsk'),
      ('assets/vocab/hsk6_a.json', 'hsk'),
      ('assets/vocab/hsk6_b.json', 'hsk'),
      ('assets/vocab/departments.json', 'department'),
      ('assets/vocab/daily_nature_a.json', 'daily_nature'),
      ('assets/vocab/daily_nature_b.json', 'daily_nature'),
      ('assets/vocab/daily_nature_c.json', 'daily_nature'),
    ];

    for (final entry in files) {
      try {
        final raw = await rootBundle.loadString(entry.$1);
        final decoded = jsonDecode(raw) as Map<String, dynamic>;
        final rawGroups = (decoded['groups'] as List<dynamic>? ?? []);
        for (final g in rawGroups) {
          final gm = g as Map<String, dynamic>;
          final gid = (gm['id'] ?? '').toString();
          final gTitle = (gm['title'] ?? '').toString();
          final gSub = (gm['subtitle'] ?? '').toString();
          final rawWords = (gm['words'] as List<dynamic>? ?? []);
          final parsedWords = rawWords
              .map((w) => VocabWord.fromJson(
                    w as Map<String, dynamic>,
                    gid,
                    gTitle,
                  ))
              .toList();
          groups.add(VocabGroup(
            id: gid,
            section: entry.$2,
            title: gTitle,
            subtitle: gSub,
            words: parsedWords,
          ));
          allWords.addAll(parsedWords);
        }
      } catch (_) {}
    }

    hanziChapters
        .addAll(await _loadHanziAsset('assets/vocab/hanzi_course_300.json'));
    hanziHsk3Chapters
        .addAll(await _loadHanziAsset('assets/vocab/hanzi_course_hsk3.json'));
    hanziHsk4Chapters
        .addAll(await _loadHanziAsset('assets/vocab/hanzi_course_hsk4.json'));
    hanziHsk5Chapters
        .addAll(await _loadHanziAsset('assets/vocab/hanzi_course_hsk5.json'));
    hanziHsk6Chapters
        .addAll(await _loadHanziAsset('assets/vocab/hanzi_course_hsk6.json'));

    hsk1DialogueChapters
        .addAll(await _loadDialogueAsset('assets/vocab/hsk1_dialogues.json'));
    hsk2DialogueChapters
        .addAll(await _loadDialogueAsset('assets/vocab/hsk2_dialogues.json'));
    hsk3DialogueChapters
        .addAll(await _loadDialogueAsset('assets/vocab/hsk3_dialogues.json'));
    hsk4aDialogueChapters.addAll(
        await _loadDialogueAsset('assets/vocab/hsk4_a_dialogues.json'));
    hsk4bDialogueChapters.addAll(
        await _loadDialogueAsset('assets/vocab/hsk4_b_dialogues.json'));

    // নতুন দুটি JSON ফাইল লোড করা
    hsk2RealLifeDialogues.addAll(
      await _loadJsonListAsset('assets/vocab/hsk2_real_life_dialogues.json'),
    );
    hsk2ListeningParagraphs.addAll(
      await _loadJsonListAsset('assets/vocab/hsk2_listening_paragraphs.json'),
    );

    for (final path in [
      'assets/vocab/pinin-chart.json',
      'assets/vocab/pinyin_chart.json',
    ]) {
      try {
        final pRaw = await rootBundle.loadString(path);
        final decoded = jsonDecode(pRaw) as Map<String, dynamic>;
        pinyinChart = PinyinChartData.fromJson(decoded);
        break;
      } catch (_) {}
    }

    try {
      final tonesRaw =
          await rootBundle.loadString('assets/vocab/pinyin_tones.json');
      final decodedTones = jsonDecode(tonesRaw) as Map<String, dynamic>;
      pinyinTonesMastery = PinyinTonesMasteryData.fromJson(decodedTones);
    } catch (_) {}

    try {
      final wheelRaw =
          await rootBundle.loadString('assets/vocab/word_wheels.json');
      final decodedWheel = jsonDecode(wheelRaw) as Map<String, dynamic>;
      final rawCats = (decodedWheel['categories'] as List<dynamic>? ?? []);
      wordWheelCategories.addAll(
        rawCats.map(
            (c) => WordWheelCategory.fromJson(c as Map<String, dynamic>)),
      );
    } catch (_) {}

    try {
      final strokesRaw =
          await rootBundle.loadString('assets/vocab/hanzi_strokes.json');
      final decodedStrokes = jsonDecode(strokesRaw) as Map<String, dynamic>;
      hanziStrokes.addAll(decodedStrokes);
    } catch (_) {}

    try {
      final tenseRaw =
          await rootBundle.loadString('assets/vocab/tense_patterns.json');
      final decodedTense = jsonDecode(tenseRaw) as Map<String, dynamic>;
      final levelsMap = decodedTense['levels'] as Map<String, dynamic>? ?? {};
      levelsMap.forEach((key, value) {
        if (value is List) {
          tensePatternsByLevel[key.toLowerCase()] = value
              .map((e) =>
                  TensePatternItem.fromJson(e as Map<String, dynamic>))
              .toList();
        }
      });
    } catch (_) {}

    _loaded = true;
  }

  /// Active Recall Typing Quiz-এর জন্য সিলেক্ট করা টপিক/লেভেল অনুযায়ী শব্দ ফিল্টার করা
  List<VocabWord> getQuizPool({
    required Set<String> selectedSources,
    required Set<String> favoriteWordKeys,
  }) {
    final result = <VocabWord>[];
    final seen = <String>{};

    void addWord(VocabWord w) {
      final key = '${w.hanzi}_${w.pinyin}';
      if (seen.add(key)) result.add(w);
    }

    for (final g in groups) {
      final gid = g.id.toLowerCase();
      final gTitle = g.title.toLowerCase();

      if (selectedSources.contains('hsk1') &&
          g.section == 'hsk' &&
          (gid == 'hsk1' || gTitle.contains('hsk 1'))) {
        g.words.forEach(addWord);
      } else if (selectedSources.contains('hsk2') &&
          g.section == 'hsk' &&
          (gid == 'hsk2' || gTitle.contains('hsk 2'))) {
        g.words.forEach(addWord);
      } else if (selectedSources.contains('hsk3') &&
          g.section == 'hsk' &&
          (gid == 'hsk3' || gTitle.contains('hsk 3'))) {
        g.words.forEach(addWord);
      } else if (selectedSources.contains('hsk4') &&
          g.section == 'hsk' &&
          (gid.startsWith('hsk4') || gTitle.contains('hsk 4'))) {
        g.words.forEach(addWord);
      } else if (selectedSources.contains('hsk5') &&
          g.section == 'hsk' &&
          (gid.startsWith('hsk5') || gTitle.contains('hsk 5'))) {
        g.words.forEach(addWord);
      } else if (selectedSources.contains('hsk6') &&
          g.section == 'hsk' &&
          (gid.startsWith('hsk6') || gTitle.contains('hsk 6'))) {
        g.words.forEach(addWord);
      } else if (selectedSources.contains('department') &&
          g.section == 'department') {
        g.words.forEach(addWord);
      } else if (selectedSources.contains('daily_nature') &&
          g.section == 'daily_nature') {
        g.words.forEach(addWord);
      }
    }

    if (selectedSources.contains('favorites')) {
      for (final w in allWords) {
        if (favoriteWordKeys.contains(w.hanzi) ||
            favoriteWordKeys.contains('${w.groupId}::${w.hanzi}') ||
            favoriteWordKeys.contains('${w.hanzi}_${w.pinyin}')) {
          addWord(w);
        }
      }
    }

    return result;
  }

  Map<String, dynamic>? getStrokeData(String char) {
    final key = char.trim();
    if (key.isEmpty) return null;
    final data = hanziStrokes[key];
    if (data is Map<String, dynamic>) return data;
    return null;
  }

  List<VocabGroup> bySection(String section) =>
      groups.where((g) => g.section == section).toList();

  List<String> getAllCustomDiaryTags() {
    final seen = <String>{};
    final result = <String>[];
    for (final g in groups) {
      if (g.section == 'department' || g.section == 'daily_nature') {
        for (final w in g.words) {
          final t = w.tag.trim();
          if (t.isNotEmpty && t != 'All' && seen.add(t)) {
            result.add(t);
          }
        }
      }
    }
    return result;
  }

  List<VocabGroup> filteredSectionGroups(
      String section, Set<String>? activeDiaryTags) {
    final rawGroups = bySection(section);
    if (activeDiaryTags == null) return rawGroups;
    if (activeDiaryTags.isEmpty) return [];

    final filtered = <VocabGroup>[];
    for (final g in rawGroups) {
      final matchingWords =
          g.words.where((w) => activeDiaryTags.contains(w.tag.trim())).toList();
      if (matchingWords.isNotEmpty) {
        filtered.add(VocabGroup(
          id: g.id,
          section: g.section,
          title: g.title,
          subtitle: '${matchingWords.length} Selected Words',
          words: matchingWords,
        ));
      }
    }
    return filtered;
  }

  VocabGroup? byId(String id) {
    for (final g in groups) {
      if (g.id == id) return g;
    }
    return null;
  }

  PinnedVocabSlice? resolvePinnedSlice(String pinKey) {
    final parts = pinKey.split('::');
    final groupId = parts.first;
    final tag = parts.length > 1 ? parts[1] : 'All';
    final g = byId(groupId);
    if (g == null) return null;
    final words =
        tag == 'All' ? g.words : g.words.where((w) => w.tag == tag).toList();
    final title = tag == 'All' ? g.title : '${g.title} • $tag';
    return PinnedVocabSlice(
      pinKey: pinKey,
      groupId: groupId,
      tag: tag,
      displayTitle: title,
      group: g,
      words: words,
    );
  }

  List<VocabWord> search(
    String query, {
    List<VocabWord>? pool,
    Set<String>? activeDiaryTags,
  }) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return [];
    final qClean = stripPinyinTones(q);
    final source = pool ?? allWords;

    return source.where((w) {
      if (activeDiaryTags != null &&
          (w.groupId.isNotEmpty && byId(w.groupId)?.section != 'hsk')) {
        if (!activeDiaryTags.contains(w.tag.trim())) return false;
      }

      if (w.hanzi.contains(q)) return true;
      if (w.bn.toLowerCase().contains(q)) return true;
      if (w.pron.toLowerCase().contains(q)) return true;
      if (w.en.toLowerCase().contains(q)) return true;
      if (w.pinyin.toLowerCase().contains(q)) return true;
      if (qClean.isNotEmpty && stripPinyinTones(w.pinyin).contains(qClean)) {
        return true;
      }
      return false;
    }).toList();
  }
}

// ============================================================================
// 3. SHARED AUDIO GROUPING HELPER & CONFIRM DELETE DIALOG
// ============================================================================

scanCourseAudioTracks(String courseId) async {
  final base = await getApplicationDocumentsDirectory();
  final audioDir = Directory('${base.path}/hsk_offline/$courseId/audio');
  final grouped = <String, List<File>>{};
  if (await audioDir.exists()) {
    final files = audioDir
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) =>
            f.path.toLowerCase().endsWith('.mp3') ||
            f.path.toLowerCase().endsWith('.m4a') ||
            f.path.toLowerCase().endsWith('.wav'))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));

    for (final f in files) {
      final name = f.uri.pathSegments.last;
      final match = RegExp(r'(\d{2})').firstMatch(name);
      final lessonKey =
          match != null ? 'LESSON ${match.group(1)}' : 'AUDIO TRACKS';
      grouped.putIfAbsent(lessonKey, () => []).add(f);
    }
  }
  return grouped;
}

Future<bool> showConfirmDeleteDialog(
  BuildContext context, {
  required String title,
  required String message,
}) async {
  final result = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: Text(message),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: Colors.red.shade700),
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('Delete'),
        ),
      ],
    ),
  );
  return result ?? false;
}

// ============================================================================
// 4. GLOBAL BACKGROUND AUDIO SERVICE (ANDROID: JUST_AUDIO | LINUX: FFPLAY + TIMER)
// ============================================================================

class GlobalAudioService extends ChangeNotifier {
  static final GlobalAudioService instance = GlobalAudioService._();
  GlobalAudioService._() {
    _init();
  }

  final AudioPlayer player = AudioPlayer();

  // লিনাক্সের জন্য আলাদা ব্যাকগ্রাউন্ড অডিও প্রসেস ও টাইমার
  Process? _linuxAudioProc;
  Timer? _linuxPositionTimer;
  bool _linuxStoppedManually = false;

  String courseId = '';
  String courseTitle = '';
  List<String> allLessonNames = [];
  Map<String, List<File>> allLessonTracks = {};
  int lessonIndex = 0;
  int trackIndex = 0;

  double speed = 1.0;
  bool singleTrackLoop = false;
  bool allLessonsContinuous = false;
  int shadowingGapSeconds = 0;
  bool _waitingGap = false;
  Uri? _cachedArtUri;

  bool hideGlobalMiniPlayer = false;
  bool isMiniPlayerDismissed = false;

  Duration position = Duration.zero;
  Duration duration = Duration.zero;
  bool isPlaying = false;

  void Function({
    required String courseId,
    required String label,
    required String type,
    int lessonIndex,
  })? onTrackPlayedCallback;

  Future<Uri?> _getAppArtUri() async {
    if (_cachedArtUri != null) return _cachedArtUri;
    try {
      final dir = await getTemporaryDirectory();
      final iconFile = File('${dir.path}/hsk_notif_art.png');
      if (!await iconFile.exists()) {
        final bytes = await rootBundle.load('assets/icon.png');
        await iconFile.writeAsBytes(bytes.buffer.asUint8List());
      }
      _cachedArtUri = Uri.file(iconFile.path);
      return _cachedArtUri;
    } catch (_) {
      return null;
    }
  }

  List<File> get currentTracks {
    if (allLessonNames.isEmpty) return [];
    final safeIdx = lessonIndex.clamp(0, allLessonNames.length - 1);
    return allLessonTracks[allLessonNames[safeIdx]] ?? [];
  }

  String get currentLessonName {
    if (allLessonNames.isEmpty) return '';
    return allLessonNames[lessonIndex.clamp(0, allLessonNames.length - 1)];
  }

  String get currentTrackCleanName {
    final list = currentTracks;
    if (list.isEmpty) return '';
    final idx = trackIndex.clamp(0, list.length - 1);
    return list[idx]
        .uri
        .pathSegments
        .last
        .replaceAll('.mp3', '')
        .replaceAll('.m4a', '')
        .replaceAll('.wav', '');
  }

  bool get hasLoadedLesson => currentTracks.isNotEmpty;

  bool get shouldShowGlobalMiniPlayer =>
      hasLoadedLesson && !hideGlobalMiniPlayer && !isMiniPlayerDismissed;

  void setHideGlobalMiniPlayer(bool hide) {
    if (hideGlobalMiniPlayer == hide) return;
    hideGlobalMiniPlayer = hide;
    notifyListeners();
  }

  void toggleGlobalMiniPlayerVisibility() {
    if (!hasLoadedLesson) return;
    isMiniPlayerDismissed = !isMiniPlayerDismissed;
    if (!isMiniPlayerDismissed) {
      hideGlobalMiniPlayer = false;
    }
    notifyListeners();
  }

  Future<void> _stopLinuxProcess() async {
    _linuxStoppedManually = true;
    _linuxPositionTimer?.cancel();
    _linuxPositionTimer = null;
    if (_linuxAudioProc != null) {
      _linuxAudioProc!.kill();
      _linuxAudioProc = null;
    }
  }

  /// ffprobe দিয়ে অডিও ফাইলের মোট দৈর্ঘ্য (Duration) বের করা
  Future<Duration> _probeLinuxDuration(String path) async {
    try {
      final res = await Process.run('ffprobe', [
        '-v',
        'error',
        '-show_entries',
        'format=duration',
        '-of',
        'default=noprint_wrappers=1:nokey=1',
        path,
      ]);
      final raw = res.stdout.toString().trim();
      final sec = double.tryParse(raw);
      if (sec != null && sec > 0) {
        return Duration(milliseconds: (sec * 1000).round());
      }
    } catch (_) {}
    return Duration.zero;
  }

  Future<void> _playLinuxFile(File file) async {
    await _stopLinuxProcess();
    _linuxStoppedManually = false;
    isPlaying = true;
    isMiniPlayerDismissed = false;
    position = Duration.zero;
    duration = await _probeLinuxDuration(file.path);
    notifyListeners();

    try {
      final args = <String>[
        '-nodisp',
        '-autoexit',
        '-loglevel',
        'quiet',
        if (speed != 1.0) ...['-af', 'atempo=$speed'],
        file.path,
      ];
      final proc = await Process.start('ffplay', args);
      _linuxAudioProc = proc;

      // প্রতি ২৫০ মিলিসেকেন্ড পরপর টাইমার ও স্লাইডার আপডেট
      _linuxPositionTimer = Timer.periodic(
        const Duration(milliseconds: 250),
        (t) {
          if (!isPlaying || _linuxAudioProc != proc) {
            t.cancel();
            return;
          }
          final stepMs = (250 * speed).round();
          final next = position + Duration(milliseconds: stepMs);
          if (duration > Duration.zero && next >= duration) {
            position = duration;
          } else {
            position = next;
          }
          notifyListeners();
        },
      );

      proc.exitCode.then((_) {
        if (_linuxAudioProc == proc) {
          _linuxPositionTimer?.cancel();
          _linuxPositionTimer = null;
          _linuxAudioProc = null;
          isPlaying = false;
          notifyListeners();
          if (!_linuxStoppedManually) {
            _handlePlaylistCompleted();
          }
        }
      });
    } catch (_) {
      isPlaying = false;
      notifyListeners();
    }
  }

  Future<void> dismissAndStopMiniPlayer() async {
    isMiniPlayerDismissed = true;
    if (Platform.isLinux) {
      await _stopLinuxProcess();
    } else {
      await player.stop();
    }
    isPlaying = false;
    position = Duration.zero;
    notifyListeners();
  }

  Future<void> _init() async {
    if (Platform.isLinux) return;

    try {
      final session = await AudioSession.instance;
      await session.configure(const AudioSessionConfiguration.music());
    } catch (_) {}

    player.positionStream.listen((p) {
      position = p;
      if (singleTrackLoop &&
          duration > Duration.zero &&
          p >= duration - const Duration(milliseconds: 250)) {
        _repeatCurrentTrack();
      }
      notifyListeners();
    });

    player.durationStream.listen((d) {
      if (d != null) {
        duration = d;
        notifyListeners();
      }
    });

    player.playingStream.listen((playing) {
      isPlaying = playing;
      if (playing) {
        isMiniPlayerDismissed = false;
      }
      notifyListeners();
    });

    player.currentIndexStream.listen((idx) {
      if (idx != null && idx != trackIndex && idx < currentTracks.length) {
        trackIndex = idx;
        _notifyProgressSaved();
        notifyListeners();
      }
    });

    player.playerStateStream.listen((state) {
      if (state.processingState == ProcessingState.completed) {
        _handlePlaylistCompleted();
      }
    });
  }

  bool _isRepeating = false;
  Future<void> _repeatCurrentTrack() async {
    if (_isRepeating) return;
    _isRepeating = true;
    try {
      if (shadowingGapSeconds > 0) {
        if (!Platform.isLinux) await player.pause();
        await Future.delayed(Duration(seconds: shadowingGapSeconds));
      }
      if (Platform.isLinux) {
        if (currentTracks.isNotEmpty) {
          await _playLinuxFile(
            currentTracks[trackIndex.clamp(0, currentTracks.length - 1)],
          );
        }
      } else {
        await player.seek(Duration.zero, index: trackIndex);
        await player.play();
      }
    } finally {
      await Future.delayed(const Duration(milliseconds: 400));
      _isRepeating = false;
    }
  }

  Future<void> loadLessonAndPlay({
    required String courseId,
    required String courseTitle,
    required List<String> allLessonNames,
    required Map<String, List<File>> allLessonTracks,
    required int lessonIndex,
    int initialTrackIndex = 0,
    bool autoPlay = true,
  }) async {
    this.courseId = courseId;
    this.courseTitle = courseTitle;
    this.allLessonNames = allLessonNames;
    this.allLessonTracks = allLessonTracks;
    this.lessonIndex = lessonIndex.clamp(0, allLessonNames.length - 1);
    trackIndex = initialTrackIndex;
    isMiniPlayerDismissed = false;

    final tracks = currentTracks;
    if (tracks.isEmpty) return;

    if (Platform.isLinux) {
      if (autoPlay) {
        await _playLinuxFile(tracks[trackIndex.clamp(0, tracks.length - 1)]);
        _notifyProgressSaved();
      } else {
        notifyListeners();
      }
      return;
    }

    final artUri = await _getAppArtUri();

    final sources = <AudioSource>[];
    for (int i = 0; i < tracks.length; i++) {
      final f = tracks[i];
      final clean = f.uri.pathSegments.last
          .replaceAll('.mp3', '')
          .replaceAll('.m4a', '');
      sources.add(
        AudioSource.uri(
          Uri.file(f.path),
          tag: MediaItem(
            id: '${courseId}_${currentLessonName}_$i',
            album: '$courseTitle • $currentLessonName',
            title: 'Track ${i + 1} ($clean)',
            artist: 'HSK Study • AHM',
            artUri: artUri,
            playable: true,
          ),
        ),
      );
    }

    try {
      final playlist = ConcatenatingAudioSource(children: sources);
      await player.setAudioSource(
        playlist,
        initialIndex: trackIndex.clamp(0, tracks.length - 1),
      );
      await player.setLoopMode(LoopMode.off);
      await player.setSpeed(speed);
      if (autoPlay) {
        await player.play();
        _notifyProgressSaved();
      }
      notifyListeners();
    } catch (_) {}
  }

  void _notifyProgressSaved() {
    onTrackPlayedCallback?.call(
      courseId: courseId,
      label: '$courseTitle • $currentLessonName',
      type: 'audio',
      lessonIndex: lessonIndex,
    );
  }

  Future<void> _handlePlaylistCompleted() async {
    if (_waitingGap) return;
    if (singleTrackLoop) {
      await _repeatCurrentTrack();
      return;
    }

    if (shadowingGapSeconds > 0) {
      _waitingGap = true;
      await Future.delayed(Duration(seconds: shadowingGapSeconds));
      _waitingGap = false;
    }

    if (Platform.isLinux) {
      await nextTrack();
      return;
    }

    if (allLessonsContinuous && allLessonNames.length > 1) {
      final nextLesson = (lessonIndex + 1) % allLessonNames.length;
      await loadLessonAndPlay(
        courseId: courseId,
        courseTitle: courseTitle,
        allLessonNames: allLessonNames,
        allLessonTracks: allLessonTracks,
        lessonIndex: nextLesson,
        initialTrackIndex: 0,
        autoPlay: true,
      );
    } else {
      await player.seek(Duration.zero, index: 0);
      await player.play();
    }
  }

  Future<void> playTrackAt(int idx) async {
    if (currentTracks.isEmpty) return;
    final safe = idx.clamp(0, currentTracks.length - 1);
    trackIndex = safe;
    isMiniPlayerDismissed = false;
    if (Platform.isLinux) {
      await _playLinuxFile(currentTracks[safe]);
    } else {
      await player.seek(Duration.zero, index: safe);
      await player.play();
    }
    _notifyProgressSaved();
    notifyListeners();
  }

  Future<void> togglePlayPause() async {
    if (Platform.isLinux) {
      if (isPlaying) {
        await _stopLinuxProcess();
        isPlaying = false;
      } else if (currentTracks.isNotEmpty) {
        await _playLinuxFile(
          currentTracks[trackIndex.clamp(0, currentTracks.length - 1)],
        );
      }
      notifyListeners();
      return;
    }

    if (isPlaying) {
      await player.pause();
    } else {
      isMiniPlayerDismissed = false;
      await player.play();
    }
    notifyListeners();
  }

  Future<void> nextTrack() async {
    final list = currentTracks;
    if (list.isEmpty) return;

    if (trackIndex < list.length - 1) {
      await playTrackAt(trackIndex + 1);
    } else if (allLessonsContinuous && allLessonNames.length > 1) {
      final nextLesson = (lessonIndex + 1) % allLessonNames.length;
      await loadLessonAndPlay(
        courseId: courseId,
        courseTitle: courseTitle,
        allLessonNames: allLessonNames,
        allLessonTracks: allLessonTracks,
        lessonIndex: nextLesson,
        initialTrackIndex: 0,
        autoPlay: true,
      );
    } else {
      await playTrackAt(0);
    }
  }

  Future<void> previousTrack() async {
    final list = currentTracks;
    if (list.isEmpty) return;

    if (trackIndex > 0) {
      await playTrackAt(trackIndex - 1);
    } else {
      await playTrackAt(0);
    }
  }

  Future<void> rewindSeconds(int sec) async {
    if (Platform.isLinux) return;
    final target = position - Duration(seconds: sec);
    await player.seek(target < Duration.zero ? Duration.zero : target);
  }

  Future<void> cycleSpeed() async {
    const speeds = [0.75, 1.0, 1.25];
    final nextIdx = (speeds.indexOf(speed) + 1) % speeds.length;
    speed = speeds[nextIdx];
    if (Platform.isLinux) {
      if (isPlaying && currentTracks.isNotEmpty) {
        await _playLinuxFile(
          currentTracks[trackIndex.clamp(0, currentTracks.length - 1)],
        );
      }
    } else {
      await player.setSpeed(speed);
    }
    notifyListeners();
  }

  Future<void> toggleSingleTrackLoop() async {
    singleTrackLoop = !singleTrackLoop;
    if (!Platform.isLinux) {
      await player.setLoopMode(LoopMode.off);
    }
    notifyListeners();
  }
}

// ============================================================================
// 5. APP STATE, PREFERENCES & GLOBAL PARALLEL BACKGROUND DOWNLOAD MANAGER
// ============================================================================

const String kDeveloperFacebookUrl = 'https://www.facebook.com/officialahm';

class AppState extends ChangeNotifier {
  bool isDarkMode = false;
  bool allLessonsContinuous = false;
  double defaultSpeed = 1.0;
  int shadowingGapSeconds = 0;

  // v1.3.0+ States
  double ttsSpeed = 0.9; // 0.6x to 1.2x
  int strokeAnimSeconds = 2; // 1s থেকে 5s পর্যন্ত প্রতি স্ট্রোকের গতি
  bool dialogueShowPinyin = true;
  bool dialogueShowMeaning = true;
  bool dialogueShowWordByWord = true;

  // নতুন: Active Recall Typing Quiz ফিল্টার ও মোড পারসিস্টেন্স
  Set<String> quizSelectedSources = {'hsk1', 'hsk2'};
  String quizMode = 'hanzi_to_pinyin'; // hanzi_to_pinyin | pinyin_to_hanzi | bn_to_hanzi

  bool showOnboarding = false;
  bool _initialized = false;
  Set<String> widgetEnabledLevels = {'hsk1', 'hsk2'};
  Map<String, Set<String>> favoriteAudioTracksByCourse = {};

  Set<String> widgetDiaryTags = {};

  Set<String> favoriteSliceKeys = {};
  Set<String> favoriteWordKeys = {};

  String lastStudiedLabel = '';
  String lastStudiedCourseId = '';
  String lastStudiedType = '';
  int lastLessonIndex = 0;

  final Map<String, DownloadTaskStatus> activeDownloads = {};
  final Map<String, String> downloadErrors = {};
  int offlineVersionCounter = 0;

  final Set<String> cachedPdfReady = {};
  final Set<String> cachedAudioReady = {};
  final Map<String, Map<String, List<File>>> cachedLessonTracks = {};

  bool get isInitialized => _initialized;

  DownloadTaskStatus getTaskStatus(String courseId, {required bool isZip}) {
    final key = '${courseId}_${isZip ? 'audio' : 'pdf'}';
    return activeDownloads[key] ?? const DownloadTaskStatus();
  }

  Future<void> syncCourseOfflineCache({
    required String courseId,
    required bool pdfExists,
    required Map<String, List<File>> lessonTracks,
  }) async {
    final audioExists = lessonTracks.isNotEmpty;
    bool changed = false;

    if (pdfExists) {
      if (cachedPdfReady.add(courseId)) changed = true;
    } else {
      if (cachedPdfReady.remove(courseId)) changed = true;
    }

    if (audioExists) {
      if (cachedAudioReady.add(courseId)) changed = true;
      cachedLessonTracks[courseId] = lessonTracks;
    } else {
      if (cachedAudioReady.remove(courseId)) changed = true;
      cachedLessonTracks.remove(courseId);
    }

    if (changed) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList('cached_pdf_ready', cachedPdfReady.toList());
      await prefs.setStringList(
          'cached_audio_ready', cachedAudioReady.toList());
      notifyListeners();
    }
  }

  Future<void> startBackgroundDownload({
    required HskCourseItem course,
    required bool isZip,
  }) async {
    final key = '${course.id}_${isZip ? 'audio' : 'pdf'}';
    if (activeDownloads[key]?.isDownloading == true) return;

    downloadErrors.remove(key);
    activeDownloads[key] = const DownloadTaskStatus(
      isDownloading: true,
      progress: 0.0,
      statusText: 'Connecting to server...',
    );
    notifyListeners();

    final client = http.Client();
    try {
      final base = await getApplicationDocumentsDirectory();
      final dir = Directory('${base.path}/hsk_offline/${course.id}');
      if (!await dir.exists()) await dir.create(recursive: true);

      final candidates =
          isZip ? course.audioZipCandidates : course.pdfCandidates;
      http.StreamedResponse? validResp;
      String matchedName = candidates.first;

      for (final candidate in candidates) {
        final url = Uri.parse('$kGithubReleaseBaseUrl$candidate');
        final req = http.Request('GET', url);
        final resp = await client.send(req);
        if (resp.statusCode == 200) {
          validResp = resp;
          matchedName = candidate;
          break;
        }
      }

      if (validResp == null) {
        throw Exception('File not found on release ($matchedName)');
      }

      final total = validResp.contentLength ?? 0;
      final bytes = <int>[];
      int received = 0;
      int lastNotifyMs = 0;

      await for (final chunk in validResp.stream) {
        bytes.addAll(chunk);
        received += chunk.length;
        final now = DateTime.now().millisecondsSinceEpoch;
        if (now - lastNotifyMs > 180) {
          lastNotifyMs = now;
          final pct = total > 0 ? (received / total) : 0.0;
          final pctLabel =
              total > 0 ? ' (${(pct * 100).toStringAsFixed(0)}%)' : '';
          activeDownloads[key] = DownloadTaskStatus(
            isDownloading: true,
            progress: pct,
            statusText: 'Downloading $matchedName$pctLabel...',
          );
          notifyListeners();
        }
      }

      final prefs = await SharedPreferences.getInstance();

      if (isZip) {
        activeDownloads[key] = const DownloadTaskStatus(
          isDownloading: true,
          progress: 0.98,
          statusText: 'Extracting audio lessons...',
        );
        notifyListeners();

        final archive = ZipDecoder().decodeBytes(bytes);
        final audioDir = Directory('${dir.path}/audio');
        if (!await audioDir.exists()) await audioDir.create(recursive: true);
        for (final item in archive) {
          if (item.isFile) {
            final cleanName = item.name.split('/').last;
            if (cleanName.isEmpty || cleanName.startsWith('.')) continue;
            final outFile = File('${audioDir.path}/$cleanName');
            await outFile.writeAsBytes(item.content as List<int>);
          }
        }
        final grouped = await scanCourseAudioTracks(course.id);
        if (grouped.isNotEmpty) {
          cachedAudioReady.add(course.id);
          cachedLessonTracks[course.id] = grouped;
          await prefs.setStringList(
              'cached_audio_ready', cachedAudioReady.toList());
        }
      } else {
        final outFile = File('${dir.path}/${course.primaryPdfName}');
        await outFile.writeAsBytes(bytes);
        cachedPdfReady.add(course.id);
        await prefs.setStringList('cached_pdf_ready', cachedPdfReady.toList());
      }

      activeDownloads.remove(key);
      offlineVersionCounter++;
      notifyListeners();
    } catch (e) {
      activeDownloads.remove(key);
      downloadErrors[key] = e.toString();
      notifyListeners();
    } finally {
      client.close();
    }
  }

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    isDarkMode = prefs.getBool('dark_mode') ?? false;
    allLessonsContinuous = prefs.getBool('all_lessons_continuous') ?? false;
    defaultSpeed = prefs.getDouble('default_speed') ?? 1.0;
    shadowingGapSeconds = prefs.getInt('shadowing_gap') ?? 0;

    strokeAnimSeconds = (prefs.getInt('stroke_anim_seconds') ?? 2).clamp(1, 5);
    dialogueShowPinyin = prefs.getBool('dialogue_show_pinyin') ?? true;
    dialogueShowMeaning = prefs.getBool('dialogue_show_meaning') ?? true;
    dialogueShowWordByWord = prefs.getBool('dialogue_show_word_by_word') ?? true;

    // কুইজ সেটিংস লোড করা
    final savedQuizSources = prefs.getStringList('quiz_selected_sources');
    if (savedQuizSources != null && savedQuizSources.isNotEmpty) {
      quizSelectedSources = savedQuizSources.toSet();
    } else {
      quizSelectedSources = {'hsk1', 'hsk2'};
    }
    quizMode = prefs.getString('quiz_mode') ?? 'hanzi_to_pinyin';

    cachedPdfReady
      ..clear()
      ..addAll(prefs.getStringList('cached_pdf_ready') ?? const []);
    cachedAudioReady
      ..clear()
      ..addAll(prefs.getStringList('cached_audio_ready') ?? const []);

    ttsSpeed = (prefs.getDouble('tts_speed') ?? 0.9).clamp(0.6, 1.2);
    await TtsService.instance.init(ttsSpeed);

    final seenOnboarding = prefs.getBool('onboarding_seen_v140') ?? false;
    showOnboarding = !seenOnboarding;

    widgetEnabledLevels = await HskHomeWidgetManager.getEnabledLevels(prefs);

    await VocabRepository.instance.ensureLoaded();

    widgetDiaryTags =
        (prefs.getStringList('widget_diary_tags') ?? []).toSet();

    final rawAudioFavs = prefs.getString('fav_audio_tracks_map');
    if (rawAudioFavs != null) {
      try {
        final decoded = jsonDecode(rawAudioFavs) as Map<String, dynamic>;
        favoriteAudioTracksByCourse = decoded.map(
          (k, v) => MapEntry(k, (v as List<dynamic>).map((e) => '$e').toSet()),
        );
      } catch (_) {}
    }

    final audioSvc = GlobalAudioService.instance;
    audioSvc.allLessonsContinuous = allLessonsContinuous;
    audioSvc.speed = defaultSpeed;
    audioSvc.shadowingGapSeconds = shadowingGapSeconds;
    audioSvc.onTrackPlayedCallback = updateLastStudied;

    final rawSlices = prefs.getStringList('fav_groups') ?? [];
    favoriteSliceKeys =
        rawSlices.map((e) => e.contains('::') ? e : '$e::All').toSet();
    favoriteWordKeys = (prefs.getStringList('fav_words') ?? []).toSet();

    lastStudiedLabel = prefs.getString('last_studied_label') ?? '';
    lastStudiedCourseId = prefs.getString('last_studied_course') ?? '';
    lastStudiedType = prefs.getString('last_studied_type') ?? 'pdf';
    lastLessonIndex = prefs.getInt('last_lesson_index') ?? 0;

    await HskHomeWidgetManager.refreshRandomWord(prefs: prefs);

    _initialized = true;
    notifyListeners();
  }

  Future<void> setQuizSelectedSources(Set<String> sources) async {
    quizSelectedSources =
        sources.isEmpty ? {'hsk1', 'hsk2'} : Set<String>.from(sources);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
        'quiz_selected_sources', quizSelectedSources.toList());
    notifyListeners();
  }

  Future<void> setQuizMode(String mode) async {
    quizMode = mode;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('quiz_mode', mode);
    notifyListeners();
  }

  Future<void> setStrokeAnimSeconds(int sec) async {
    strokeAnimSeconds = sec.clamp(1, 5);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('stroke_anim_seconds', strokeAnimSeconds);
    notifyListeners();
  }

  Future<void> setDialogueShowPinyin(bool val) async {
    dialogueShowPinyin = val;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('dialogue_show_pinyin', val);
    notifyListeners();
  }

  Future<void> setDialogueShowMeaning(bool val) async {
    dialogueShowMeaning = val;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('dialogue_show_meaning', val);
    notifyListeners();
  }

  Future<void> setDialogueShowWordByWord(bool val) async {
    dialogueShowWordByWord = val;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('dialogue_show_word_by_word', val);
    notifyListeners();
  }

  Future<void> saveWidgetDiaryTags(Set<String> selectedTags) async {
    widgetDiaryTags = Set<String>.from(selectedTags);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('widget_diary_tags', selectedTags.toList());
    if (widgetEnabledLevels.isEmpty && widgetDiaryTags.isEmpty) {
      widgetEnabledLevels = {'hsk1'};
      await prefs.setStringList(
          'widget_enabled_levels', widgetEnabledLevels.toList());
    }
    await HskHomeWidgetManager.refreshRandomWord(prefs: prefs);
    notifyListeners();
  }

  Future<void> completeOnboarding() async {
    showOnboarding = false;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('onboarding_seen_v140', true);
    notifyListeners();
  }

  Future<void> setTtsSpeed(double val) async {
    ttsSpeed = val.clamp(0.6, 1.2);
    await TtsService.instance.setSpeed(ttsSpeed);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble('tts_speed', ttsSpeed);
    notifyListeners();
  }

  Future<void> toggleWidgetLevel(String levelId, bool enabled) async {
    final next = Set<String>.from(widgetEnabledLevels);
    if (enabled) {
      next.add(levelId);
    } else {
      if (next.length <= 1 && widgetDiaryTags.isEmpty) return;
      next.remove(levelId);
    }
    widgetEnabledLevels = next;
    await HskHomeWidgetManager.setEnabledLevels(next);
    notifyListeners();
  }

  Set<String> getFavoriteTrackPaths(String courseId) =>
      favoriteAudioTracksByCourse[courseId] ?? <String>{};

  bool isAudioTrackFavorite(String courseId, String filePath) =>
      getFavoriteTrackPaths(courseId).contains(filePath);

  Future<void> toggleFavoriteAudioTrack(
      String courseId, String filePath) async {
    final current = Set<String>.from(getFavoriteTrackPaths(courseId));
    if (current.contains(filePath)) {
      current.remove(filePath);
    } else {
      current.add(filePath);
    }
    favoriteAudioTracksByCourse[courseId] = current;
    final prefs = await SharedPreferences.getInstance();
    final encodable = favoriteAudioTracksByCourse.map(
      (k, v) => MapEntry(k, v.toList()),
    );
    await prefs.setString('fav_audio_tracks_map', jsonEncode(encodable));
    notifyListeners();
  }

  Future<void> toggleDarkMode(bool val) async {
    isDarkMode = val;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('dark_mode', val);
    notifyListeners();
  }

  Future<void> setAllLessonsContinuous(bool val) async {
    allLessonsContinuous = val;
    GlobalAudioService.instance.allLessonsContinuous = val;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('all_lessons_continuous', val);
    notifyListeners();
  }

  Future<void> setDefaultSpeed(double spd) async {
    defaultSpeed = spd;
    GlobalAudioService.instance.speed = spd;
    await GlobalAudioService.instance.player.setSpeed(spd);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble('default_speed', spd);
    notifyListeners();
  }

  Future<void> setShadowingGap(int sec) async {
    shadowingGapSeconds = sec;
    GlobalAudioService.instance.shadowingGapSeconds = sec;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('shadowing_gap', sec);
    notifyListeners();
  }

  String makeSliceKey(String groupId, String tag) => '$groupId::$tag';

  bool isSlicePinned(String groupId, String tag) =>
      favoriteSliceKeys.contains(makeSliceKey(groupId, tag));

  bool isAnySlicePinnedForGroup(String groupId) =>
      favoriteSliceKeys.any((k) => k.startsWith('$groupId::'));

  Future<void> toggleFavoriteSlice(String groupId, String tag) async {
    final key = makeSliceKey(groupId, tag);
    if (favoriteSliceKeys.contains(key)) {
      favoriteSliceKeys.remove(key);
    } else {
      favoriteSliceKeys.add(key);
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('fav_groups', favoriteSliceKeys.toList());
    notifyListeners();
  }

  Future<void> toggleFavoriteWord(String wordKey) async {
    if (favoriteWordKeys.contains(wordKey)) {
      favoriteWordKeys.remove(wordKey);
    } else {
      favoriteWordKeys.add(wordKey);
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('fav_words', favoriteWordKeys.toList());
    if (widgetEnabledLevels.contains(HskHomeWidgetManager.favoritesTopicId)) {
      await HskHomeWidgetManager.refreshRandomWord(prefs: prefs);
    }
    notifyListeners();
  }

  Future<void> updateLastStudied({
    required String courseId,
    required String label,
    required String type,
    int lessonIndex = 0,
  }) async {
    lastStudiedCourseId = courseId;
    lastStudiedLabel = label;
    lastStudiedType = type;
    lastLessonIndex = lessonIndex;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('last_studied_course', courseId);
    await prefs.setString('last_studied_label', label);
    await prefs.setString('last_studied_type', type);
    await prefs.setInt('last_lesson_index', lessonIndex);
    notifyListeners();
  }
}

// ============================================================================
// 5B. SINGLE 3D VINTAGE CHINESE WELCOME SCREEN (NO IMAGE ASSET REQUIRED)
// ============================================================================

class OnboardingScreen extends StatefulWidget {
  final AppState appState;
  const OnboardingScreen({super.key, required this.appState});

  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends State<OnboardingScreen>
    with SingleTickerProviderStateMixin {
  late final AnimationController _animController;
  late final Animation<Offset> _slideAnimation;
  late final Animation<double> _fadeAnimation;

  static const List _features = [
    {
      'badge': '书',
      'title': 'HSK 1-6 BOOKS & AUDIO',
      'desc': 'Offline PDF reader with loop & shadowing audio player',
      'icon': Icons.menu_book_rounded,
    },
    {
      'badge': '听',
      'title': 'LISTENING & TONE QUIZ',
      'desc': '1,200+ HSK 1-4B words, voice tone practice & auto-resume',
      'icon': Icons.headphones_rounded,
    },
    {
      'badge': '字',
      'title': 'HANZI WRITING & DIALOGUES',
      'desc': 'HSK 1-4B dialogues, pinyin charts & stroke writing grid',
      'icon': Icons.brush_rounded,
    },
    {
      'badge': '语',
      'title': 'VOCAB BANK & DICTIONARY',
      'desc': 'HSK 1-6 & daily-life words with Bangla/English & POS colors',
      'icon': Icons.translate_rounded,
    },
    {
      'badge': '声',
      'title': 'WIDGET & VOICE SETTINGS',
      'desc': 'Live home screen widgets, dual voice choices & storage manager',
      'icon': Icons.widgets_rounded,
    },
    {
      'badge': '记',
      'title': 'MY GRAMMAR & PERSONAL NOTES',
      'desc': 'Import own PDFs and write quick study notes offline',
      'icon': Icons.edit_note_rounded,
    },
  ];

  @override
  void initState() {
    super.initState();
    _animController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 520),
    );
    _slideAnimation = Tween<Offset>(
      begin: const Offset(0, 0.16),
      end: Offset.zero,
    ).animate(
      CurvedAnimation(parent: _animController, curve: Curves.easeOutCubic),
    );
    _fadeAnimation = CurvedAnimation(
      parent: _animController,
      curve: Curves.easeIn,
    );
    _animController.forward();
  }

  @override
  void dispose() {
    _animController.dispose();
    super.dispose();
  }

  void _finishOnboarding() {
    widget.appState.completeOnboarding();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF420509),
      body: SafeArea(
        child: FadeTransition(
          opacity: _fadeAnimation,
          child: SlideTransition(
            position: _slideAnimation,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(32),
                  gradient: const LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Color(0xFF9E111B),
                      Color(0xFF7B0B13),
                      Color(0xFF5A060C),
                    ],
                  ),
                  border: Border.all(
                    color: const Color(0xFFE6C15A),
                    width: 2.2,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.55),
                      blurRadius: 24,
                      offset: const Offset(0, 12),
                    ),
                    BoxShadow(
                      color: const Color(0xFFFFD54F).withValues(alpha: 0.14),
                      blurRadius: 14,
                      spreadRadius: 1,
                    ),
                  ],
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(30),
                  child: Column(
                    children: [
                      // TOP 3D IMPERIAL HEADER BANNER
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              Colors.black.withValues(alpha: 0.25),
                              Colors.transparent,
                            ],
                          ),
                          border: Border(
                            bottom: BorderSide(
                              color: const Color(0xFFE6C15A)
                                  .withValues(alpha: 0.35),
                            ),
                          ),
                        ),
                        child: Column(
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 14, vertical: 4),
                              decoration: BoxDecoration(
                                color: const Color(0xFF4A0509),
                                borderRadius: BorderRadius.circular(20),
                                border: Border.all(
                                  color: const Color(0xFFE6C15A)
                                      .withValues(alpha: 0.7),
                                ),
                              ),
                              child: const Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(Icons.temple_buddhist_rounded,
                                      size: 16, color: Color(0xFFFFD54F)),
                                  SizedBox(width: 6),
                                  Text(
                                    'IMPERIAL EDITION • OFFLINE',
                                    style: TextStyle(
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.bold,
                                      letterSpacing: 1.1,
                                      color: Color(0xFFFFE082),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 8),
                            const Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Text(
                                  '汉语 ',
                                  style: TextStyle(
                                    fontSize: 27,
                                    fontWeight: FontWeight.w900,
                                    color: Color(0xFFFFD54F),
                                    shadows: [
                                      Shadow(
                                        color: Colors.black54,
                                        offset: Offset(0, 2),
                                        blurRadius: 4,
                                      ),
                                    ],
                                  ),
                                ),
                                Text(
                                  'HSK STUDY',
                                  style: TextStyle(
                                    fontSize: 26,
                                    fontWeight: FontWeight.w900,
                                    letterSpacing: 0.8,
                                    color: Colors.white,
                                    shadows: [
                                      Shadow(
                                        color: Colors.black54,
                                        offset: Offset(0, 2),
                                        blurRadius: 4,
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 3),
                            const Text(
                              'Your Ultimate Offline Mandarin & HSK Mastery Suite',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 12.2,
                                fontWeight: FontWeight.w600,
                                color: Color(0xFFFFECB3),
                              ),
                            ),
                            const SizedBox(height: 2),
                            const Text(
                              'Curated by AHM',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.bold,
                                color: Colors.white70,
                              ),
                            ),
                          ],
                        ),
                      ),

                      // MIDDLE 6 X 3D FEATURE CARDS
                      Expanded(
                        child: ListView.separated(
                          padding: const EdgeInsets.fromLTRB(14, 10, 14, 8),
                          itemCount: _features.length,
                          separatorBuilder: (_, __) =>
                              const SizedBox(height: 8),
                          itemBuilder: (context, index) {
                            final f = _features[index];
                            return Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 11, vertical: 8.5),
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(15),
                                gradient: const LinearGradient(
                                  begin: Alignment.topLeft,
                                  end: Alignment.bottomRight,
                                  colors: [
                                    Color(0xFFFFFDF7),
                                    Color(0xFFF6E7C8),
                                  ],
                                ),
                                border: Border.all(
                                  color: const Color(0xFFD4AF37),
                                  width: 1.3,
                                ),
                                boxShadow: [
                                  const BoxShadow(
                                    color: Color(0xFF3E0307),
                                    offset: Offset(0, 3),
                                    blurRadius: 0,
                                  ),
                                  BoxShadow(
                                    color: Colors.black.withValues(alpha: 0.22),
                                    offset: const Offset(0, 5),
                                    blurRadius: 8,
                                  ),
                                ],
                              ),
                              child: Row(
                                children: [
                                  Container(
                                    width: 40,
                                    height: 40,
                                    decoration: BoxDecoration(
                                      borderRadius: BorderRadius.circular(11),
                                      gradient: const LinearGradient(
                                        begin: Alignment.topLeft,
                                        end: Alignment.bottomRight,
                                        colors: [
                                          Color(0xFFC62828),
                                          Color(0xFF7A0C14),
                                        ],
                                      ),
                                      border: Border.all(
                                        color: const Color(0xFFFFD54F),
                                        width: 1.3,
                                      ),
                                      boxShadow: [
                                        BoxShadow(
                                          color: Colors.black
                                              .withValues(alpha: 0.25),
                                          offset: const Offset(0, 2),
                                          blurRadius: 3,
                                        ),
                                      ],
                                    ),
                                    alignment: Alignment.center,
                                    child: Text(
                                      f['badge'] as String,
                                      style: const TextStyle(
                                        fontSize: 19,
                                        fontWeight: FontWeight.bold,
                                        color: Color(0xFFFFE082),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 11),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          f['title'] as String,
                                          style: const TextStyle(
                                            fontSize: 12.5,
                                            fontWeight: FontWeight.w900,
                                            color: Color(0xFF4A060B),
                                            letterSpacing: 0.3,
                                          ),
                                        ),
                                        const SizedBox(height: 1.5),
                                        Text(
                                          f['desc'] as String,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 11.2,
                                            height: 1.25,
                                            fontWeight: FontWeight.w600,
                                            color: Color(0xFF3E2723),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Icon(
                                    f['icon'] as IconData,
                                    size: 18,
                                    color: const Color(0xFF9B111E),
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                      ),

                      // BOTTOM 3D START LEARNING BUTTON
                      Padding(
                        padding: const EdgeInsets.fromLTRB(14, 6, 14, 14),
                        child: GestureDetector(
                          onTap: _finishOnboarding,
                          child: Container(
                            width: double.infinity,
                            height: 48,
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(16),
                              gradient: const LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: [
                                  Color(0xFFFFE57F),
                                  Color(0xFFD4AF37),
                                  Color(0xFFB2891E),
                                ],
                              ),
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.75),
                                width: 1.2,
                              ),
                              boxShadow: [
                                const BoxShadow(
                                  color: Color(0xFF3A0306),
                                  offset: Offset(0, 4),
                                  blurRadius: 0,
                                ),
                                BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.35),
                                  offset: const Offset(0, 7),
                                  blurRadius: 12,
                                ),
                              ],
                            ),
                            alignment: Alignment.center,
                            child: const Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Text(
                                  'START LEARNING',
                                  style: TextStyle(
                                    fontSize: 15.5,
                                    fontWeight: FontWeight.w900,
                                    letterSpacing: 1.1,
                                    color: Color(0xFF4A060B),
                                  ),
                                ),
                                SizedBox(width: 8),
                                Icon(
                                  Icons.arrow_forward_rounded,
                                  color: Color(0xFF4A060B),
                                  size: 21,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ============================================================================
// 6. ROOT APPLICATION & FULL-SIZE PERSISTENT GLOBAL AUDIO PLAYER
// ============================================================================

class HskApp extends StatefulWidget {
  const HskApp({super.key});

  @override
  State<HskApp> createState() => _HskAppState();
}

class _HskAppState extends State<HskApp> {
  final AppState _state = AppState();

  @override
  void initState() {
    super.initState();
    _state.load();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _state,
      builder: (context, _) {
        final lightTheme = ThemeData(
          useMaterial3: true,
          brightness: Brightness.light,
          scaffoldBackgroundColor: kPorcelainWhite,
          colorScheme: ColorScheme.fromSeed(
            seedColor: kImperialRed,
            primary: kImperialRed,
            surface: Colors.white,
          ),
          appBarTheme: const AppBarTheme(
            backgroundColor: kImperialRed,
            foregroundColor: Colors.white,
            elevation: 0,
          ),
        );

        final darkTheme = ThemeData(
          useMaterial3: true,
          brightness: Brightness.dark,
          scaffoldBackgroundColor: kNightDark,
          colorScheme: ColorScheme.fromSeed(
            seedColor: kImperialRed,
            brightness: Brightness.dark,
            primary: const Color(0xFFEF5350),
            surface: kNightCard,
          ),
          appBarTheme: const AppBarTheme(
            backgroundColor: Color(0xFF8E0000),
            foregroundColor: Colors.white,
            elevation: 0,
          ),
        );

        return MaterialApp(
          navigatorKey: kRootNavigatorKey,
          title: 'HSK Study • AHM',
          debugShowCheckedModeBanner: false,
          theme: lightTheme,
          darkTheme: darkTheme,
          themeMode: _state.isDarkMode ? ThemeMode.dark : ThemeMode.light,
          builder: (context, child) {
            if (_state.showOnboarding) {
              return child ?? const SizedBox.shrink();
            }
            return GlobalMiniAudioShell(
              appState: _state,
              child: child ?? const SizedBox.shrink(),
            );
          },
          home: !_state.isInitialized
              ? const Scaffold(
                  backgroundColor: kPorcelainWhite,
                  body: Center(
                    child: CircularProgressIndicator(color: kImperialRed),
                  ),
                )
              : (_state.showOnboarding
                  ? OnboardingScreen(appState: _state)
                  : HomeScreen(appState: _state)),
        );
      },
    );
  }
}

/// সার্বজনীন হেডফোন টগল বাটন (যেকোনো স্ক্রিনের AppBar-এ ব্যবহারের জন্য)
class GlobalAudioToggleIcon extends StatelessWidget {
  const GlobalAudioToggleIcon({super.key});

  @override
  Widget build(BuildContext context) {
    final audio = GlobalAudioService.instance;
    return AnimatedBuilder(
      animation: audio,
      builder: (context, _) {
        if (!audio.hasLoadedLesson) return const SizedBox.shrink();
        final isVisible = !audio.isMiniPlayerDismissed;
        return IconButton(
          tooltip: isVisible ? 'Hide Audio Bar' : 'Show Audio Bar',
          icon: Icon(
            isVisible ? Icons.headset_rounded : Icons.headset_off_rounded,
          ),
          onPressed: audio.toggleGlobalMiniPlayerVisibility,
        );
      },
    );
  }
}

class GlobalMiniAudioShell extends StatelessWidget {
  final AppState appState;
  final Widget child;

  const GlobalMiniAudioShell({
    super.key,
    required this.appState,
    required this.child,
  });

  String _fmt(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  String _shortLevelLabel(String courseTitle, String courseId) {
    for (final n in ['1', '2', '3', '4', '5', '6']) {
      if (courseTitle.contains('HSK $n') || courseId.contains(n)) {
        return 'HSK $n';
      }
    }
    return courseTitle.isNotEmpty ? courseTitle : 'HSK';
  }

  /// কোনো নতুন PDF না খুলেই সরাসরি নির্বাচিত HSK লেভেলের অডিও লোড ও প্লে করে
  Future<void> _switchBookLevel(String selectedLevel) async {
    final levelNum = selectedLevel.replaceAll('HSK ', '').trim();
    HskCourseItem? targetCourse;

    for (final c in kAllCourses) {
      if (c.id.contains(levelNum) || c.title.contains(selectedLevel)) {
        targetCourse = c;
        break;
      }
    }

    if (targetCourse == null) return;

    final tracks = await scanCourseAudioTracks(targetCourse.id);
    if (tracks.isEmpty) {
      final ctx = kRootNavigatorKey.currentContext;
      if (ctx != null && ctx.mounted) {
        ScaffoldMessenger.of(ctx).showSnackBar(
          SnackBar(
            content: Text(
              '${targetCourse.title}-এর অডিও ডাউনলোড করা নেই। আগে অডিও প্যাক ডাউনলোড করে নিন।',
            ),
          ),
        );
      }
      return;
    }

    final names = tracks.keys.toList()..sort();
    await GlobalAudioService.instance.loadLessonAndPlay(
      courseId: targetCourse.id,
      courseTitle: targetCourse.title,
      allLessonNames: names,
      allLessonTracks: tracks,
      lessonIndex: 0,
      autoPlay: true,
    );
  }

  void _openLessonPicker(GlobalAudioService audio) {
    final navCtx = kRootNavigatorKey.currentContext;
    if (navCtx == null || audio.allLessonNames.isEmpty) return;
    final isDark = appState.isDarkMode;

    showModalBottomSheet(
      context: navCtx,
      backgroundColor: isDark ? kNightCard : Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.all(14),
                child: Text(
                  'Select Lesson',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    color: kImperialRed,
                  ),
                ),
              ),
              const Divider(height: 1),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: audio.allLessonNames.length,
                  itemBuilder: (_, i) {
                    final selected = i == audio.lessonIndex;
                    return ListTile(
                      leading: Icon(
                        Icons.menu_book_rounded,
                        color: selected ? kImperialRed : Colors.grey,
                      ),
                      title: Text(
                        audio.allLessonNames[i],
                        style: TextStyle(
                          fontWeight:
                              selected ? FontWeight.bold : FontWeight.normal,
                          color: selected ? kImperialRed : null,
                        ),
                      ),
                      trailing: selected
                          ? const Icon(Icons.check_circle_rounded,
                              color: kImperialRed)
                          : null,
                      onTap: () {
                        Navigator.pop(ctx);
                        audio.loadLessonAndPlay(
                          courseId: audio.courseId,
                          courseTitle: audio.courseTitle,
                          allLessonNames: audio.allLessonNames,
                          allLessonTracks: audio.allLessonTracks,
                          lessonIndex: i,
                          autoPlay: true,
                        );
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  void _openHskLevelPicker(GlobalAudioService audio) {
    final navCtx = kRootNavigatorKey.currentContext;
    if (navCtx == null) return;
    final isDark = appState.isDarkMode;
    const levels = ['HSK 1', 'HSK 2', 'HSK 3', 'HSK 4', 'HSK 5', 'HSK 6'];

    showModalBottomSheet(
      context: navCtx,
      backgroundColor: isDark ? kNightCard : Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.all(14),
                child: Text(
                  'Switch HSK Level (Audio Only)',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    color: kImperialRed,
                  ),
                ),
              ),
              const Divider(height: 1),
              ...levels.map((lvl) {
                final active =
                    _shortLevelLabel(audio.courseTitle, audio.courseId) == lvl;
                return ListTile(
                  leading: Icon(
                    Icons.library_books_rounded,
                    color: active ? kImperialRed : Colors.grey,
                  ),
                  title: Text(
                    lvl,
                    style: TextStyle(
                      fontWeight: active ? FontWeight.bold : FontWeight.normal,
                      color: active ? kImperialRed : null,
                    ),
                  ),
                  trailing: active
                      ? const Icon(Icons.check_circle_rounded,
                          color: kImperialRed)
                      : null,
                  onTap: () {
                    Navigator.pop(ctx);
                    _switchBookLevel(lvl);
                  },
                );
              }),
            ],
          ),
        );
      },
    );
  }

  void _openTrackPicker(GlobalAudioService audio) {
    final navCtx = kRootNavigatorKey.currentContext;
    final tracks = audio.currentTracks;
    if (navCtx == null || tracks.isEmpty) return;
    final isDark = appState.isDarkMode;

    showModalBottomSheet(
      context: navCtx,
      backgroundColor: isDark ? kNightCard : Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.all(14),
                child: Text(
                  'Select Track',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    color: kImperialRed,
                  ),
                ),
              ),
              const Divider(height: 1),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: tracks.length,
                  itemBuilder: (_, i) {
                    final selected = i == audio.trackIndex;
                    return ListTile(
                      leading: Icon(
                        Icons.audiotrack_rounded,
                        color: selected ? kImperialRed : Colors.grey,
                      ),
                      title: Text(
                        'Track ${i + 1} / ${tracks.length}',
                        style: TextStyle(
                          fontWeight:
                              selected ? FontWeight.bold : FontWeight.normal,
                          color: selected ? kImperialRed : null,
                        ),
                      ),
                      trailing: selected
                          ? const Icon(Icons.play_circle_fill_rounded,
                              color: kImperialRed)
                          : null,
                      onTap: () {
                        Navigator.pop(ctx);
                        audio.playTrackAt(i);
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  void _openFullPlayer() {
    final audio = GlobalAudioService.instance;
    final nav = kRootNavigatorKey.currentState;
    if (nav != null && audio.allLessonNames.isNotEmpty) {
      nav.push(
        MaterialPageRoute(
          builder: (_) => LessonAudioPlayerScreen(
            courseId: audio.courseId,
            courseTitle: audio.courseTitle,
            allLessonNames: audio.allLessonNames,
            allLessonTracks: audio.allLessonTracks,
            initialLessonIndex: audio.lessonIndex,
            appState: appState,
          ),
        ),
      );
    }
  }

  Widget _buildSeekBar(GlobalAudioService audio, int totalMs, double progress,
      {double height = 14}) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final barWidth = constraints.maxWidth;
        void seekAt(double dx) {
          if (totalMs <= 0 || barWidth <= 0) return;
          final ratio = (dx / barWidth).clamp(0.0, 1.0);
          audio.player.seek(Duration(milliseconds: (totalMs * ratio).toInt()));
        }

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (d) => seekAt(d.localPosition.dx),
          onHorizontalDragUpdate: (d) => seekAt(d.localPosition.dx),
          child: SizedBox(
            height: height,
            child: Stack(
              alignment: Alignment.centerLeft,
              children: [
                Container(
                  height: 3,
                  width: barWidth,
                  decoration: BoxDecoration(
                    color: kImperialRed.withValues(alpha: 0.22),
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
                Container(
                  height: 3,
                  width: barWidth * progress,
                  decoration: BoxDecoration(
                    color: kImperialRed,
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
                Positioned(
                  left: (barWidth * progress - 5)
                      .clamp(0.0, (barWidth - 10).clamp(0.0, barWidth)),
                  child: Container(
                    width: 10,
                    height: 10,
                    decoration: const BoxDecoration(
                      color: kImperialRed,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final audio = GlobalAudioService.instance;
    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;

    return AnimatedBuilder(
      animation: Listenable.merge([appState, audio]),
      builder: (context, _) {
        final showBar = audio.shouldShowGlobalMiniPlayer;
        final isDark = appState.isDarkMode;
        final totalMs = audio.duration.inMilliseconds;
        final posMs = audio.position.inMilliseconds;
        final progress =
            totalMs > 0 ? (posMs / totalMs).clamp(0.0, 1.0) : 0.0;

        final lessonNames = audio.allLessonNames;
        final safeLessonIdx = lessonNames.isEmpty
            ? 0
            : audio.lessonIndex.clamp(0, lessonNames.length - 1);
        final activeLessonLabel =
            lessonNames.isNotEmpty ? lessonNames[safeLessonIdx] : 'LESSON';

        final activeTracks = audio.currentTracks;
        final safeTrackIdx = activeTracks.isEmpty
            ? 0
            : audio.trackIndex.clamp(0, activeTracks.length - 1);
        final activeTrackLabel = activeTracks.isNotEmpty
            ? 'Track ${safeTrackIdx + 1}/${activeTracks.length}'
            : 'Track';

        return Column(
          children: [
            Expanded(child: child),
            if (showBar)
              Material(
                elevation: 14,
                color: isDark ? kNightCard : const Color(0xFFFFF5F5),
                child: SafeArea(
                  top: false,
                  child: Container(
                    padding: isLandscape
                        ? const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 3)
                        : const EdgeInsets.fromLTRB(12, 4, 12, 4),
                    decoration: BoxDecoration(
                      border: Border(
                        top: BorderSide(
                          color: kImperialRed.withValues(alpha: 0.30),
                          width: 1.2,
                        ),
                      ),
                    ),
                    child: isLandscape
                        // ----------------------------------------------------
                        // LANDSCAPE MODE: ১ লাইনের স্মার্ট ও স্লিম অডিও বার
                        // ----------------------------------------------------
                        ? Row(
                            children: [
                              // Lesson Picker (Compact)
                              InkWell(
                                borderRadius: BorderRadius.circular(6),
                                onTap: () => _openLessonPicker(audio),
                                child: Padding(
                                  padding:
                                      const EdgeInsets.symmetric(horizontal: 4),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      GestureDetector(
                                        onTap: _openFullPlayer,
                                        child: const Icon(
                                            Icons.menu_book_rounded,
                                            size: 14,
                                            color: kImperialRed),
                                      ),
                                      const SizedBox(width: 3),
                                      ConstrainedBox(
                                        constraints:
                                            const BoxConstraints(maxWidth: 95),
                                        child: Text(
                                          activeLessonLabel,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            fontWeight: FontWeight.bold,
                                            color: isDark
                                                ? Colors.white
                                                : kImperialRed,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                              const SizedBox(width: 4),
                              // HSK Switcher (Compact)
                              InkWell(
                                borderRadius: BorderRadius.circular(6),
                                onTap: () => _openHskLevelPicker(audio),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 6, vertical: 2),
                                  decoration: BoxDecoration(
                                    color:
                                        kImperialRed.withValues(alpha: 0.10),
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Text(
                                    _shortLevelLabel(
                                        audio.courseTitle, audio.courseId),
                                    style: const TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.bold,
                                      color: kImperialRed,
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 4),
                              // Track Picker (Compact)
                              InkWell(
                                borderRadius: BorderRadius.circular(6),
                                onTap: () => _openTrackPicker(audio),
                                child: Text(
                                  activeTracks.isNotEmpty
                                      ? '${safeTrackIdx + 1}/${activeTracks.length}'
                                      : '-',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold,
                                    color: isDark
                                        ? Colors.white70
                                        : kImperialRed,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              // Seek Bar + Time
                              Text(_fmt(audio.position),
                                  style: const TextStyle(fontSize: 10)),
                              const SizedBox(width: 6),
                              Expanded(
                                child: _buildSeekBar(audio, totalMs, progress,
                                    height: 16),
                              ),
                              const SizedBox(width: 6),
                              Text(_fmt(audio.duration),
                                  style: const TextStyle(fontSize: 10)),
                              const SizedBox(width: 6),
                              // Compact Playback Controls
                              TextButton(
                                style: TextButton.styleFrom(
                                  minimumSize: const Size(34, 24),
                                  padding: EdgeInsets.zero,
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                ),
                                onPressed: audio.cycleSpeed,
                                child: Text(
                                  '${audio.speed}x',
                                  style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 11,
                                    color: kImperialRed,
                                  ),
                                ),
                              ),
                              IconButton(
                                visualDensity: VisualDensity.compact,
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(
                                    minWidth: 30, minHeight: 30),
                                icon: const Icon(Icons.skip_previous_rounded,
                                    size: 20),
                                onPressed: audio.previousTrack,
                              ),
                              InkWell(
                                borderRadius: BorderRadius.circular(18),
                                onTap: audio.togglePlayPause,
                                child: Container(
                                  width: 30,
                                  height: 30,
                                  decoration: const BoxDecoration(
                                    color: kImperialRed,
                                    shape: BoxShape.circle,
                                  ),
                                  child: Icon(
                                    audio.isPlaying
                                        ? Icons.pause_rounded
                                        : Icons.play_arrow_rounded,
                                    color: Colors.white,
                                    size: 18,
                                  ),
                                ),
                              ),
                              IconButton(
                                visualDensity: VisualDensity.compact,
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(
                                    minWidth: 30, minHeight: 30),
                                icon: const Icon(Icons.skip_next_rounded,
                                    size: 20),
                                onPressed: audio.nextTrack,
                              ),
                              IconButton(
                                visualDensity: VisualDensity.compact,
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(
                                    minWidth: 28, minHeight: 28),
                                icon: Icon(
                                  audio.singleTrackLoop
                                      ? Icons.repeat_one_rounded
                                      : Icons.repeat_rounded,
                                  size: 17,
                                  color: audio.singleTrackLoop
                                      ? kImperialRed
                                      : (isDark
                                          ? Colors.white70
                                          : Colors.black87),
                                ),
                                onPressed: audio.toggleSingleTrackLoop,
                              ),
                            ],
                          )
                        // ----------------------------------------------------
                        // PORTRAIT MODE: হালকা স্লিম (ক্রস বাটন ছাড়া)
                        // ----------------------------------------------------
                        : Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              // 3-PART HEADER: LESSON | HSK LEVEL | TRACK (× বাদ দেওয়া হয়েছে)
                              Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  // ১. বাম পাশে: LESSON পিকার
                                  Flexible(
                                    flex: 3,
                                    child: InkWell(
                                      borderRadius: BorderRadius.circular(6),
                                      onTap: () => _openLessonPicker(audio),
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(
                                            vertical: 2, horizontal: 2),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            GestureDetector(
                                              onTap: _openFullPlayer,
                                              child: const Icon(
                                                  Icons.menu_book_rounded,
                                                  size: 14,
                                                  color: kImperialRed),
                                            ),
                                            const SizedBox(width: 4),
                                            Flexible(
                                              child: Text(
                                                activeLessonLabel,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  fontSize: 12,
                                                  fontWeight: FontWeight.bold,
                                                  color: isDark
                                                      ? Colors.white
                                                      : kImperialRed,
                                                ),
                                              ),
                                            ),
                                            Icon(
                                              Icons.arrow_drop_down_rounded,
                                              size: 17,
                                              color: isDark
                                                  ? Colors.white
                                                  : kImperialRed,
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),

                                  // ২. মাঝখানে: HSK বইয়ের লেভেল সুইচার (শুধু অডিও)
                                  Flexible(
                                    flex: 2,
                                    child: InkWell(
                                      borderRadius: BorderRadius.circular(8),
                                      onTap: () => _openHskLevelPicker(audio),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 8, vertical: 2),
                                        decoration: BoxDecoration(
                                          color: kImperialRed.withValues(
                                              alpha: 0.10),
                                          borderRadius:
                                              BorderRadius.circular(8),
                                          border: Border.all(
                                            color: kImperialRed.withValues(
                                                alpha: 0.35),
                                          ),
                                        ),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Text(
                                              _shortLevelLabel(
                                                  audio.courseTitle,
                                                  audio.courseId),
                                              style: const TextStyle(
                                                fontSize: 11.5,
                                                fontWeight: FontWeight.bold,
                                                color: kImperialRed,
                                              ),
                                            ),
                                            const Icon(
                                              Icons.arrow_drop_down_rounded,
                                              size: 16,
                                              color: kImperialRed,
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),

                                  // ৩. ডান পাশে: শুধু Track 1/5 পিকার
                                  Flexible(
                                    flex: 3,
                                    child: Align(
                                      alignment: Alignment.centerRight,
                                      child: InkWell(
                                        borderRadius: BorderRadius.circular(6),
                                        onTap: () => _openTrackPicker(audio),
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(
                                              vertical: 2, horizontal: 2),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Flexible(
                                                child: Text(
                                                  activeTrackLabel,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 11.5,
                                                    fontWeight: FontWeight.bold,
                                                    color: isDark
                                                        ? Colors.white
                                                        : kImperialRed,
                                                  ),
                                                ),
                                              ),
                                              Icon(
                                                Icons.arrow_drop_down_rounded,
                                                size: 17,
                                                color: isDark
                                                    ? Colors.white
                                                    : kImperialRed,
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 1),
                              Row(
                                children: [
                                  Text(_fmt(audio.position),
                                      style: const TextStyle(fontSize: 10)),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: _buildSeekBar(
                                        audio, totalMs, progress,
                                        height: 14),
                                  ),
                                  const SizedBox(width: 8),
                                  Text(_fmt(audio.duration),
                                      style: const TextStyle(fontSize: 10)),
                                ],
                              ),
                              Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceEvenly,
                                children: [
                                  TextButton(
                                    style: TextButton.styleFrom(
                                      minimumSize: const Size(40, 26),
                                      padding: EdgeInsets.zero,
                                      tapTargetSize:
                                          MaterialTapTargetSize.shrinkWrap,
                                    ),
                                    onPressed: audio.cycleSpeed,
                                    child: Text(
                                      '${audio.speed}x',
                                      style: const TextStyle(
                                        fontWeight: FontWeight.bold,
                                        fontSize: 12,
                                        color: kImperialRed,
                                      ),
                                    ),
                                  ),
                                  IconButton(
                                    tooltip: '-5s Rewind',
                                    visualDensity: VisualDensity.compact,
                                    padding: EdgeInsets.zero,
                                    constraints: const BoxConstraints(
                                        minWidth: 34, minHeight: 30),
                                    icon: const Icon(Icons.replay_5_rounded,
                                        size: 20),
                                    onPressed: () => audio.rewindSeconds(5),
                                  ),
                                  IconButton(
                                    visualDensity: VisualDensity.compact,
                                    padding: EdgeInsets.zero,
                                    constraints: const BoxConstraints(
                                        minWidth: 34, minHeight: 30),
                                    icon: const Icon(
                                        Icons.skip_previous_rounded,
                                        size: 23),
                                    onPressed: audio.previousTrack,
                                  ),
                                  InkWell(
                                    borderRadius: BorderRadius.circular(20),
                                    onTap: audio.togglePlayPause,
                                    child: Container(
                                      width: 34,
                                      height: 34,
                                      decoration: const BoxDecoration(
                                        color: kImperialRed,
                                        shape: BoxShape.circle,
                                      ),
                                      child: Icon(
                                        audio.isPlaying
                                            ? Icons.pause_rounded
                                            : Icons.play_arrow_rounded,
                                        color: Colors.white,
                                        size: 21,
                                      ),
                                    ),
                                  ),
                                  IconButton(
                                    visualDensity: VisualDensity.compact,
                                    padding: EdgeInsets.zero,
                                    constraints: const BoxConstraints(
                                        minWidth: 34, minHeight: 30),
                                    icon: const Icon(Icons.skip_next_rounded,
                                        size: 23),
                                    onPressed: audio.nextTrack,
                                  ),
                                  IconButton(
                                    tooltip: audio.singleTrackLoop
                                        ? 'Repeat One (Active)'
                                        : 'Lesson Loop',
                                    visualDensity: VisualDensity.compact,
                                    padding: EdgeInsets.zero,
                                    constraints: const BoxConstraints(
                                        minWidth: 34, minHeight: 30),
                                    icon: Icon(
                                      audio.singleTrackLoop
                                          ? Icons.repeat_one_rounded
                                          : Icons.repeat_rounded,
                                      size: 20,
                                      color: audio.singleTrackLoop
                                          ? kImperialRed
                                          : (isDark
                                              ? Colors.white70
                                              : Colors.black87),
                                    ),
                                    onPressed: audio.toggleSingleTrackLoop,
                                  ),
                                ],
                              ),
                            ],
                          ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

// ============================================================================
// 7. HOME SCREEN & DRAWER (RESPONSIVE PORTRAIT + LANDSCAPE/DESKTOP ONE-VIEW)
// ============================================================================

class HomeScreen extends StatefulWidget {
  final AppState appState;
  const HomeScreen({super.key, required this.appState});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final TextEditingController _searchController = TextEditingController();
  List<VocabWord> _searchResults = [];

  void _onSearchChanged(String q) {
    setState(() {
      _searchResults = VocabRepository.instance.search(q);
    });
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  void _openGroup(VocabGroup group, {String initialTag = 'All'}) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => VocabListScreen(
          group: group,
          appState: widget.appState,
          initialTag: initialTag,
        ),
      ),
    );
  }

  void _onLevelTap(HskLevelCard level) {
    if (level.courses.length == 1) {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => CourseDetailScreen(
            course: level.courses.first,
            appState: widget.appState,
          ),
        ),
      );
    } else {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => PartSelectionScreen(
            level: level,
            appState: widget.appState,
          ),
        ),
      );
    }
  }

  Future<void> _handleSmartDirectResume() async {
    final courseId = widget.appState.lastStudiedCourseId;
    final type = widget.appState.lastStudiedType;

    if (courseId.startsWith('personal_')) {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('imported_pdf_notes');
      if (raw != null) {
        final list = (jsonDecode(raw) as List<dynamic>)
            .map((e) => ImportedPdfItem.fromJson(e as Map<String, dynamic>))
            .toList();
        for (final item in list) {
          if ('personal_${item.name.hashCode}' == courseId &&
              File(item.path).existsSync()) {
            if (!mounted) return;
            Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => FastPdfReaderScreen(
                  courseId: courseId,
                  title: item.name,
                  filePath: item.path,
                  appState: widget.appState,
                ),
              ),
            );
            return;
          }
        }
      }
    }

    final course = kAllCourses.firstWhere(
      (c) => c.id == courseId,
      orElse: () => kAllCourses.first,
    );
    final base = await getApplicationDocumentsDirectory();
    final dir = Directory('${base.path}/hsk_offline/${course.id}');
    final pdfFile = File('${dir.path}/${course.primaryPdfName}');
    final tracks = await scanCourseAudioTracks(course.id);
    final lessonNames = tracks.keys.toList()..sort();

    if (!mounted) return;

    if (type == 'audio' && lessonNames.isNotEmpty) {
      final safeIdx =
          widget.appState.lastLessonIndex.clamp(0, lessonNames.length - 1);
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => LessonAudioPlayerScreen(
            courseId: course.id,
            courseTitle: course.title,
            allLessonNames: lessonNames,
            allLessonTracks: tracks,
            initialLessonIndex: safeIdx.toInt(),
            appState: widget.appState,
          ),
        ),
      );
      return;
    }

    if (type == 'pdf' && pdfFile.existsSync()) {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => FastPdfReaderScreen(
            courseId: course.id,
            title: course.title,
            filePath: pdfFile.path,
            lessonNames: lessonNames,
            lessonTracks: tracks,
            appState: widget.appState,
          ),
        ),
      );
      return;
    }

    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => CourseDetailScreen(
          course: course,
          appState: widget.appState,
        ),
      ),
    );
  }

  Widget _buildSearchBarField(bool isDark, {bool isCompact = false}) {
    return TextField(
      controller: _searchController,
      onChanged: _onSearchChanged,
      style: TextStyle(
        color: isDark ? Colors.white : Colors.black87,
        fontSize: isCompact ? 13 : 14.5,
      ),
      decoration: InputDecoration(
        hintText: 'Search words (English / Pinyin / Hanzi / Bangla)...',
        hintStyle: TextStyle(
          fontSize: isCompact ? 12.5 : 13.5,
          color: isDark ? Colors.white60 : Colors.black45,
        ),
        prefixIcon: const Icon(Icons.search_rounded),
        suffixIcon: _searchController.text.isNotEmpty
            ? IconButton(
                icon: const Icon(Icons.close_rounded),
                onPressed: () {
                  _searchController.clear();
                  _onSearchChanged('');
                },
              )
            : null,
        filled: true,
        fillColor: isDark ? kNightCard : Colors.white,
        contentPadding: EdgeInsets.symmetric(vertical: isCompact ? 8 : 10),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide.none,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = widget.appState.isDarkMode;
    final media = MediaQuery.of(context);
    final isLandscape =
        media.orientation == Orientation.landscape || media.size.width >= 650;

    return Scaffold(
      appBar: AppBar(
        toolbarHeight: isLandscape ? 46 : null,
        title: Text(
          '汉语 HSK',
          style: TextStyle(
            fontWeight: FontWeight.bold,
            fontSize: isLandscape ? 18 : 20,
          ),
        ),
        actions: [
          IconButton(
            tooltip: 'My Favorites',
            icon: const Icon(Icons.star_rounded),
            onPressed: () {
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => FavoritesScreen(appState: widget.appState),
                ),
              );
            },
          ),
        ],
      ),
      drawer: _buildDrawer(context),
      body: isLandscape
          ? _buildLandscapeBody(isDark)
          : _buildPortraitBody(isDark),
    );
  }

  /// পোর্ট্রেট মোড (মোবাইল সোজা) — আগের ডিজাইন সম্পূর্ণ অপরিবর্তিত
  Widget _buildPortraitBody(bool isDark) {
    return Column(
      children: [
        Container(
          color: isDark ? const Color(0xFF8E0000) : kImperialRed,
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
          child: _buildSearchBarField(isDark),
        ),
        Expanded(
          child: _searchController.text.trim().isNotEmpty
              ? _buildSearchResultsList()
              : ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    if (widget.appState.lastStudiedLabel.isNotEmpty)
                      _buildSmartResumeBanner(isDark),
                    const Text(
                      'Select HSK Level',
                      style: TextStyle(
                        fontSize: 16.5,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 12),
                    GridView.builder(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      itemCount: kHskLevelCards.length,
                      gridDelegate:
                          const SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: 2,
                        mainAxisSpacing: 13,
                        crossAxisSpacing: 13,
                        childAspectRatio: 1.36,
                      ),
                      itemBuilder: (context, index) {
                        final level = kHskLevelCards[index];
                        return _build3dHskLevelCard(level, isDark);
                      },
                    ),
                    const SizedBox(height: 13),
                    _build3dPinyinCard(isDark),
                    const SizedBox(height: 11),
                    _build3dActiveRecallQuizCard(isDark),
                    const SizedBox(height: 20),
                    const Text(
                      'Personal Study Space',
                      style: TextStyle(
                        fontSize: 16.5,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 10),
                    _build3dGrammarCard(isDark),
                  ],
                ),
        ),
      ],
    );
  }

  /// ল্যান্ডস্কেপ মোবাইল / ট্যাবলেট / ল্যাপটপ (Linux Mint) — এক-স্ক্রিন কমপ্যাক্ট ভিউ
  Widget _buildLandscapeBody(bool isDark) {
    final hasResume = widget.appState.lastStudiedLabel.isNotEmpty;

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1100),
        child: _searchController.text.trim().isNotEmpty
            ? Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 6),
                    child: _buildSearchBarField(isDark, isCompact: true),
                  ),
                  Expanded(child: _buildSearchResultsList()),
                ],
              )
            : SingleChildScrollView(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // ১. সার্চ বার এবং Continue Reading ব্যানার পাশাপাশি
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Expanded(
                          flex: 3,
                          child: Container(
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                color: isDark
                                    ? Colors.white12
                                    : kImperialRed.withValues(alpha: 0.25),
                              ),
                            ),
                            child: _buildSearchBarField(isDark, isCompact: true),
                          ),
                        ),
                        if (hasResume) ...[
                          const SizedBox(width: 12),
                          Expanded(
                            flex: 2,
                            child: _buildSmartResumeBanner(
                              isDark,
                              isCompact: true,
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 8),
                    // ২. HSK 1 থেকে 6 — ৩ কলামে ২ লাইনে কমপ্যাক্ট গ্রিড
                    GridView.builder(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      itemCount: kHskLevelCards.length,
                      gridDelegate:
                          const SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: 3,
                        mainAxisSpacing: 8,
                        crossAxisSpacing: 10,
                        childAspectRatio: 2.75,
                      ),
                      itemBuilder: (context, index) {
                        final level = kHskLevelCards[index];
                        return _build3dHskLevelCard(
                          level,
                          isDark,
                          isCompact: true,
                        );
                      },
                    ),
                    const SizedBox(height: 8),
                    // ৩. দুটি লাল কার্ড পাশাপাশি (Pinyin & Active Recall Quiz)
                    Row(
                      children: [
                        Expanded(
                          child: _build3dPinyinCard(isDark, isCompact: true),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: _build3dActiveRecallQuizCard(
                            isDark,
                            isCompact: true,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    // ৪. সাদা কার্ড (My Grammar & Notes) নিচে পুরো প্রস্থ জুড়ে
                    _build3dGrammarCard(isDark, isCompact: true),
                  ],
                ),
              ),
      ),
    );
  }

  Widget _build3dHskLevelCard(
    HskLevelCard level,
    bool isDark, {
    bool isCompact = false,
  }) {
    if (isDark) {
      return InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () => _onLevelTap(level),
        child: Container(
          padding: EdgeInsets.all(isCompact ? 10 : 15),
          decoration: BoxDecoration(
            color: kNightCard,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: Colors.white12),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Flexible(
                    child: Text(
                      level.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: isCompact ? 15 : 17,
                        fontWeight: FontWeight.bold,
                        color: const Color(0xFFEF5350),
                      ),
                    ),
                  ),
                  Container(
                    padding: EdgeInsets.symmetric(
                      horizontal: isCompact ? 6 : 8,
                      vertical: isCompact ? 2 : 3,
                    ),
                    decoration: BoxDecoration(
                      color: kImperialRed.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      level.chineseBadge,
                      style: TextStyle(
                        fontSize: isCompact ? 11 : 12,
                        fontWeight: FontWeight.bold,
                        color: const Color(0xFFEF5350),
                      ),
                    ),
                  ),
                ],
              ),
              Text(
                level.subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: isCompact ? 11.5 : 13,
                  color: Colors.white70,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return GestureDetector(
      onTap: () => _onLevelTap(level),
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(isCompact ? 14 : 18),
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              Color(0xFFC62828),
              Color(0xFF9B111E),
              Color(0xFF7A0C14),
            ],
          ),
          border: Border.all(
            color: kImperialGold.withValues(alpha: 0.78),
            width: isCompact ? 1.2 : 1.5,
          ),
          boxShadow: [
            BoxShadow(
              color: const Color(0xFF5A060B),
              offset: Offset(0, isCompact ? 2.5 : 4),
              blurRadius: 0,
            ),
            BoxShadow(
              color: kImperialRed.withValues(alpha: 0.28),
              offset: Offset(0, isCompact ? 4 : 7),
              blurRadius: isCompact ? 8 : 12,
            ),
          ],
        ),
        child: Stack(
          children: [
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              height: isCompact ? 26 : 36,
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.vertical(
                    top: Radius.circular(isCompact ? 13 : 16),
                  ),
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.white.withValues(alpha: 0.16),
                      Colors.transparent,
                    ],
                  ),
                ),
              ),
            ),
            Padding(
              padding: EdgeInsets.all(isCompact ? 10 : 15),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Flexible(
                        child: Text(
                          level.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: isCompact ? 15.5 : 18,
                            fontWeight: FontWeight.bold,
                            color: Colors.white,
                            letterSpacing: 0.4,
                          ),
                        ),
                      ),
                      Container(
                        padding: EdgeInsets.symmetric(
                          horizontal: isCompact ? 6.5 : 9,
                          vertical: isCompact ? 2 : 3.5,
                        ),
                        decoration: BoxDecoration(
                          gradient: const LinearGradient(
                            colors: [Color(0xFFF6E27A), Color(0xFFD4AF37)],
                          ),
                          borderRadius:
                              BorderRadius.circular(isCompact ? 7 : 9),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.25),
                              offset: const Offset(0, 2),
                              blurRadius: 3,
                            ),
                          ],
                        ),
                        child: Text(
                          level.chineseBadge,
                          style: TextStyle(
                            fontSize: isCompact ? 11 : 12,
                            fontWeight: FontWeight.bold,
                            color: const Color(0xFF5D090E),
                          ),
                        ),
                      ),
                    ],
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Flexible(
                        child: Text(
                          level.subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: isCompact ? 11.5 : 13,
                            fontWeight: FontWeight.w600,
                            color: const Color(0xFFFFECB3),
                          ),
                        ),
                      ),
                      Icon(
                        Icons.arrow_forward_ios_rounded,
                        size: isCompact ? 11 : 13,
                        color: kImperialGold.withValues(alpha: 0.9),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _build3dPinyinCard(bool isDark, {bool isCompact = false}) {
    final repo = VocabRepository.instance;

    void openPinyin() {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => PinyinChartScreen(
            chartData: repo.pinyinChart,
            tonesData: repo.pinyinTonesMastery,
            appState: widget.appState,
          ),
        ),
      );
    }

    if (isDark) {
      return InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: openPinyin,
        child: Container(
          padding: EdgeInsets.symmetric(
            horizontal: isCompact ? 12 : 14,
            vertical: isCompact ? 9 : 11,
          ),
          decoration: BoxDecoration(
            color: kNightCard,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: Colors.white12),
          ),
          child: Row(
            children: [
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                decoration: BoxDecoration(
                  color: kImperialRed.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: const Text(
                  '拼音',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.bold,
                    color: Color(0xFFEF5350),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'Pinyin, Tones & Pitch Mastery',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: isCompact ? 13.5 : 14,
                        fontWeight: FontWeight.bold,
                        color: const Color(0xFFEF5350),
                      ),
                    ),
                    const SizedBox(height: 1),
                    const Text(
                      'Initials, Finals, Combinations & Minimal Pairs',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: Colors.white60),
                    ),
                  ],
                ),
              ),
              const Icon(Icons.chevron_right_rounded, color: Colors.white60),
            ],
          ),
        ),
      );
    }

    return GestureDetector(
      onTap: openPinyin,
      child: Container(
        width: double.infinity,
        padding: EdgeInsets.symmetric(
          horizontal: isCompact ? 12 : 14,
          vertical: isCompact ? 9 : 11,
        ),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(16),
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              Color(0xFFC62828),
              Color(0xFF9B111E),
              Color(0xFF7A0C14),
            ],
          ),
          border: Border.all(
            color: kImperialGold.withValues(alpha: 0.78),
            width: 1.4,
          ),
          boxShadow: [
            const BoxShadow(
              color: Color(0xFF5A060B),
              offset: Offset(0, 3),
              blurRadius: 0,
            ),
            BoxShadow(
              color: kImperialRed.withValues(alpha: 0.26),
              offset: const Offset(0, 6),
              blurRadius: 10,
            ),
          ],
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFFF6E27A), Color(0xFFD4AF37)],
                ),
                borderRadius: BorderRadius.circular(8),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.25),
                    offset: const Offset(0, 1.5),
                    blurRadius: 2,
                  ),
                ],
              ),
              child: const Text(
                '拼音',
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.bold,
                  color: Color(0xFF5D090E),
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'Pinyin, Tones & Pitch Mastery',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: isCompact ? 13.5 : 14.5,
                      fontWeight: FontWeight.bold,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 1),
                  const Text(
                    'Initials, Finals, Combinations & Minimal Pairs',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                      color: Color(0xFFFFECB3),
                    ),
                  ),
                ],
              ),
            ),
            Icon(
              Icons.arrow_forward_ios_rounded,
              size: 14,
              color: kImperialGold.withValues(alpha: 0.95),
            ),
          ],
        ),
      ),
    );
  }

  /// স্লিম 3D কার্ড — Active Recall Typing Quiz
  Widget _build3dActiveRecallQuizCard(bool isDark, {bool isCompact = false}) {
    void openQuiz() {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => ActiveRecallQuizScreen(appState: widget.appState),
        ),
      );
    }

    if (isDark) {
      return InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: openQuiz,
        child: Container(
          padding: EdgeInsets.symmetric(
            horizontal: isCompact ? 12 : 14,
            vertical: isCompact ? 9 : 11,
          ),
          decoration: BoxDecoration(
            color: kNightCard,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: Colors.white12),
          ),
          child: Row(
            children: [
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                decoration: BoxDecoration(
                  color: kImperialRed.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: const Text(
                  '测验',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.bold,
                    color: Color(0xFFEF5350),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'Active Recall Typing Quiz',
                      style: TextStyle(
                        fontSize: isCompact ? 13.5 : 14,
                        fontWeight: FontWeight.bold,
                        color: const Color(0xFFEF5350),
                      ),
                    ),
                    const SizedBox(height: 1),
                    const Text(
                      'Hanzi ⇄ Pinyin ⇄ বাংলা • Custom Topic Filter',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: Colors.white60),
                    ),
                  ],
                ),
              ),
              const Icon(Icons.chevron_right_rounded, color: Colors.white60),
            ],
          ),
        ),
      );
    }

    return GestureDetector(
      onTap: openQuiz,
      child: Container(
        width: double.infinity,
        padding: EdgeInsets.symmetric(
          horizontal: isCompact ? 12 : 14,
          vertical: isCompact ? 9 : 11,
        ),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(16),
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              Color(0xFFC62828),
              Color(0xFF9B111E),
              Color(0xFF7A0C14),
            ],
          ),
          border: Border.all(
            color: kImperialGold.withValues(alpha: 0.78),
            width: 1.4,
          ),
          boxShadow: [
            const BoxShadow(
              color: Color(0xFF5A060B),
              offset: Offset(0, 3),
              blurRadius: 0,
            ),
            BoxShadow(
              color: kImperialRed.withValues(alpha: 0.26),
              offset: const Offset(0, 6),
              blurRadius: 10,
            ),
          ],
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFFF6E27A), Color(0xFFD4AF37)],
                ),
                borderRadius: BorderRadius.circular(8),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.25),
                    offset: const Offset(0, 1.5),
                    blurRadius: 2,
                  ),
                ],
              ),
              child: const Text(
                '测验',
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.bold,
                  color: Color(0xFF5D090E),
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'Active Recall Typing Quiz',
                    style: TextStyle(
                      fontSize: isCompact ? 13.5 : 14.5,
                      fontWeight: FontWeight.bold,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 1),
                  const Text(
                    'Hanzi ⇄ Pinyin ⇄ বাংলা • Custom Topic Filter',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                      color: Color(0xFFFFECB3),
                    ),
                  ),
                ],
              ),
            ),
            Icon(
              Icons.arrow_forward_ios_rounded,
              size: 14,
              color: kImperialGold.withValues(alpha: 0.95),
            ),
          ],
        ),
      ),
    );
  }

  Widget _build3dGrammarCard(bool isDark, {bool isCompact = false}) {
    if (isDark) {
      return InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () {
          Navigator.push(
            context,
            MaterialPageRoute(
              builder: (_) =>
                  PersonalPdfNotesScreen(appState: widget.appState),
            ),
          );
        },
        child: Container(
          padding: EdgeInsets.all(isCompact ? 10 : 16),
          decoration: BoxDecoration(
            color: kNightCard,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: Colors.white12),
          ),
          child: Row(
            children: [
              Container(
                padding: EdgeInsets.all(isCompact ? 8 : 10),
                decoration: BoxDecoration(
                  color: kImperialRed.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(
                  Icons.picture_as_pdf_rounded,
                  color: kImperialRed,
                  size: isCompact ? 20 : 24,
                ),
              ),
              SizedBox(width: isCompact ? 10 : 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'My Grammar & Notes',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: isCompact ? 13.5 : 15.5,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Import & read your own PDF notes from phone/SD card',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: isCompact ? 11 : 12.5,
                        color: Colors.white60,
                      ),
                    ),
                  ],
                ),
              ),
              const Icon(Icons.chevron_right_rounded),
            ],
          ),
        ),
      );
    }

    return GestureDetector(
      onTap: () {
        Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => PersonalPdfNotesScreen(appState: widget.appState),
          ),
        );
      },
      child: Container(
        padding: EdgeInsets.all(isCompact ? 10 : 16),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(isCompact ? 16 : 18),
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              Color(0xFFFFFBF2),
              Color(0xFFF6E7CE),
            ],
          ),
          border: Border.all(
            color: kImperialRed.withValues(alpha: 0.55),
            width: 1.4,
          ),
          boxShadow: [
            BoxShadow(
              color: kImperialRed.withValues(alpha: 0.22),
              offset: Offset(0, isCompact ? 3 : 4),
              blurRadius: 0,
            ),
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.08),
              offset: Offset(0, isCompact ? 5 : 7),
              blurRadius: isCompact ? 9 : 12,
            ),
          ],
        ),
        child: Row(
          children: [
            Container(
              padding: EdgeInsets.all(isCompact ? 8 : 11),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [kImperialRed, kImperialDeepRed],
                ),
                borderRadius: BorderRadius.circular(13),
                border: Border.all(color: kImperialGold, width: 1),
              ),
              child: Icon(
                Icons.picture_as_pdf_rounded,
                color: Colors.white,
                size: isCompact ? 20 : 24,
              ),
            ),
            SizedBox(width: isCompact ? 10 : 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'My Grammar & Notes',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: isCompact ? 13.5 : 15.5,
                      fontWeight: FontWeight.bold,
                      color: const Color(0xFF4A070B),
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    'Import & read your own PDF notes from phone/SD card',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: isCompact ? 11 : 12.5,
                      color: Colors.black87,
                    ),
                  ),
                ],
              ),
            ),
            Icon(
              Icons.chevron_right_rounded,
              color: kImperialRed,
              size: isCompact ? 22 : 26,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSmartResumeBanner(bool isDark, {bool isCompact = false}) {
    final isAudio = widget.appState.lastStudiedType == 'audio';
    return Padding(
      padding: EdgeInsets.only(bottom: isCompact ? 0 : 14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: _handleSmartDirectResume,
        child: Container(
          padding: EdgeInsets.symmetric(
            horizontal: isCompact ? 10 : 14,
            vertical: isCompact ? 7 : 12,
          ),
          decoration: BoxDecoration(
            color: isDark ? const Color(0xFF2B1919) : const Color(0xFFFFEFEF),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: kImperialRed.withValues(alpha: 0.35),
            ),
          ),
          child: Row(
            children: [
              Icon(
                isAudio ? Icons.headphones_rounded : Icons.history_rounded,
                color: kImperialRed,
                size: isCompact ? 20 : 24,
              ),
              SizedBox(width: isCompact ? 8 : 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      isAudio ? 'Continue Listening' : 'Continue Reading',
                      style: TextStyle(
                        fontSize: isCompact ? 10 : 11,
                        fontWeight: FontWeight.w600,
                        color: isDark ? Colors.white60 : Colors.black54,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      widget.appState.lastStudiedLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: isCompact ? 12 : 13.5,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(
                Icons.play_circle_fill_rounded,
                color: kImperialRed,
                size: isCompact ? 26 : 32,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSearchResultsList() {
    if (_searchResults.isEmpty) {
      return const Center(
        child: Text('No matching words found. Try another keyword.'),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.all(14),
      itemCount: _searchResults.length,
      itemBuilder: (context, index) {
        final w = _searchResults[index];
        return VocabCardWidget(
          word: w,
          showSourceBadge: true,
          appState: widget.appState,
        );
      },
    );
  }

  Widget _buildDrawer(BuildContext context) {
    final repo = VocabRepository.instance;
    final hskGroups = repo.bySection('hsk');
    final deptGroups = repo.bySection('department');
    final dailyGroups = repo.bySection('daily_nature');

    const boldDrawerTitle = TextStyle(
      fontWeight: FontWeight.bold,
      fontSize: 15,
    );

    return Drawer(
      child: ListView(
        padding: EdgeInsets.zero,
        children: [
          const DrawerHeader(
            decoration: BoxDecoration(color: kImperialRed),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                Text(
                  '汉语 HSK Study',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 24,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                SizedBox(height: 6),
                Text(
                  'Curated by AHM • v1.3.0',
                  style: TextStyle(color: Colors.white70, fontSize: 12),
                ),
              ],
            ),
          ),
          ListTile(
            leading: const Icon(Icons.star_rounded, color: Colors.amber),
            title: const Text('My Favorites', style: boldDrawerTitle),
            onTap: () {
              Navigator.pop(context);
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => FavoritesScreen(appState: widget.appState),
                ),
              );
            },
          ),
          ListTile(
            leading: const Icon(Icons.quiz_rounded, color: kImperialRed),
            title:
                const Text('Active Recall Typing Quiz', style: boldDrawerTitle),
            onTap: () {
              Navigator.pop(context);
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) =>
                      ActiveRecallQuizScreen(appState: widget.appState),
                ),
              );
            },
          ),
          ListTile(
            leading: const Icon(Icons.edit_note_rounded, color: kImperialRed),
            title: const Text('Quick Study Notes', style: boldDrawerTitle),
            onTap: () {
              Navigator.pop(context);
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => const QuickNotesScreen(),
                ),
              );
            },
          ),
          const Divider(),
          ExpansionTile(
            initiallyExpanded: false,
            leading: const Icon(Icons.forum_rounded, color: kImperialRed),
            title: const Text(
              'Dialogues & Pinyin Mastery',
              style: boldDrawerTitle,
            ),
            children: [
              ListTile(
                dense: true,
                leading: const Icon(Icons.chat_bubble_outline_rounded,
                    size: 19, color: kImperialRed),
                title: const Text(
                  'HSK 1 Dialogues (Ch 1–15)',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: const Text('New Words + Dialogue + বাংলা ও ইংরেজি'),
                onTap: () {
                  Navigator.pop(context);
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => DialogueCourseScreen(
                        levelTitle: 'HSK 1 Dialogues',
                        chapters: repo.hsk1DialogueChapters,
                        appState: widget.appState,
                      ),
                    ),
                  );
                },
              ),
              ListTile(
                dense: true,
                leading: const Icon(Icons.chat_bubble_outline_rounded,
                    size: 19, color: kImperialRed),
                title: const Text(
                  'HSK 2 Dialogues (Ch 1–15)',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: const Text('New Words + Dialogue + বাংলা ও ইংরেজি'),
                onTap: () {
                  Navigator.pop(context);
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => DialogueCourseScreen(
                        levelTitle: 'HSK 2 Dialogues',
                        chapters: repo.hsk2DialogueChapters,
                        appState: widget.appState,
                      ),
                    ),
                  );
                },
              ),
              ListTile(
                dense: true,
                leading: const Icon(Icons.chat_bubble_outline_rounded,
                    size: 19, color: kImperialRed),
                title: const Text(
                  'HSK 3 Dialogues (Ch 1–20)',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: const Text('New Words + Dialogue + বাংলা ও ইংরেজি'),
                onTap: () {
                  Navigator.pop(context);
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => DialogueCourseScreen(
                        levelTitle: 'HSK 3 Dialogues',
                        chapters: repo.hsk3DialogueChapters,
                        appState: widget.appState,
                      ),
                    ),
                  );
                },
              ),
              if (repo.hsk4aDialogueChapters.isNotEmpty)
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.chat_bubble_outline_rounded,
                      size: 19, color: kImperialRed),
                  title: const Text(
                    'HSK 4A Dialogues (Ch 1–10)',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                  subtitle: const Text('Upper-Intermediate (上) + বাংলা অর্থ'),
                  onTap: () {
                    Navigator.pop(context);
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => DialogueCourseScreen(
                          levelTitle: 'HSK 4A Dialogues',
                          chapters: repo.hsk4aDialogueChapters,
                          appState: widget.appState,
                        ),
                      ),
                    );
                  },
                ),
              if (repo.hsk4bDialogueChapters.isNotEmpty)
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.chat_bubble_outline_rounded,
                      size: 19, color: kImperialRed),
                  title: const Text(
                    'HSK 4B Dialogues (Ch 11–20)',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                  subtitle: const Text('Upper-Intermediate (下) + বাংলা অর্থ'),
                  onTap: () {
                    Navigator.pop(context);
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => DialogueCourseScreen(
                          levelTitle: 'HSK 4B Dialogues',
                          chapters: repo.hsk4bDialogueChapters,
                          appState: widget.appState,
                        ),
                      ),
                    );
                  },
                ),
              ListTile(
                dense: true,
                leading: const Icon(Icons.grid_on_rounded,
                    size: 19, color: kImperialRed),
                title: const Text(
                  'Pinyin, Tones & Pitch Mastery',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle:
                    const Text('Combinations, Initials, Finals & Minimal Pairs'),
                onTap: () {
                  Navigator.pop(context);
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => PinyinChartScreen(
                        chartData: repo.pinyinChart,
                        tonesData: repo.pinyinTonesMastery,
                        appState: widget.appState,
                      ),
                    ),
                  );
                },
              ),
            ],
          ),
          ExpansionTile(
            initiallyExpanded: false,
            leading: const Icon(Icons.school_rounded, color: kImperialRed),
            title: const Text(
              'HSK Vocabulary Bank (1–6)',
              style: boldDrawerTitle,
            ),
            children: hskGroups.isEmpty
                ? [
                    const ListTile(
                      title: Text(
                        'Add hsk1.json – hsk6_b.json to assets/vocab/',
                        style: TextStyle(fontSize: 12),
                      ),
                    )
                  ]
                : hskGroups
                    .map((g) => ListTile(
                          dense: true,
                          title: Text(
                            g.title,
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                          subtitle: Text('${g.words.length} Words'),
                          trailing:
                              widget.appState.isAnySlicePinnedForGroup(g.id)
                                  ? const Icon(Icons.star_rounded,
                                      color: Colors.amber, size: 18)
                                  : null,
                          onTap: () {
                            Navigator.pop(context);
                            _openGroup(g);
                          },
                        ))
                    .toList(),
          ),
          if (deptGroups.isNotEmpty)
            ExpansionTile(
              initiallyExpanded: false,
              leading: const Icon(Icons.work_rounded, color: kImperialRed),
              title: const Text(
                'Professions & Designations',
                style: boldDrawerTitle,
              ),
              children: deptGroups
                  .map((g) => ListTile(
                        dense: true,
                        title: Text(
                          g.title,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        subtitle: Text(g.subtitle),
                        trailing: widget.appState.isAnySlicePinnedForGroup(g.id)
                            ? const Icon(Icons.star_rounded,
                                color: Colors.amber, size: 18)
                            : null,
                        onTap: () {
                          Navigator.pop(context);
                          _openGroup(g);
                        },
                      ))
                  .toList(),
            ),
          if (dailyGroups.isNotEmpty)
            ExpansionTile(
              initiallyExpanded: false,
              leading: const Icon(Icons.eco_rounded, color: kImperialRed),
              title: const Text(
                'Daily Life & Nature',
                style: boldDrawerTitle,
              ),
              children: dailyGroups
                  .map((g) => ListTile(
                        dense: true,
                        title: Text(
                          g.title,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        subtitle: Text(g.subtitle),
                        trailing: widget.appState.isAnySlicePinnedForGroup(g.id)
                            ? const Icon(Icons.star_rounded,
                                color: Colors.amber, size: 18)
                            : null,
                        onTap: () {
                          Navigator.pop(context);
                          _openGroup(g);
                        },
                      ))
                  .toList(),
            ),
          ListTile(
            leading: const Icon(Icons.brush_rounded, color: kImperialRed),
            title: const Text('Hanzi Writing Course', style: boldDrawerTitle),
            subtitle: const Text('HSK 1–2, HSK 3 & HSK 4 • Stroke grid'),
            onTap: () {
              Navigator.pop(context);
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) =>
                      HanziWritingCourseScreen(appState: widget.appState),
                ),
              );
            },
          ),
          ListTile(
            leading: const Icon(Icons.headphones_rounded, color: kImperialRed),
            title: const Text('Listening & Tone Quiz', style: boldDrawerTitle),
            subtitle:
                const Text('Core 100 + HSK 1–4 (1,200+ Words) • Auto-Resume'),
            onTap: () {
              Navigator.pop(context);
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => ToneQuizScreen(
                    tonesData: repo.pinyinTonesMastery,
                    appState: widget.appState,
                  ),
                ),
              );
            },
          ),
          ListTile(
            leading: const Icon(Icons.hub_rounded, color: kImperialRed),
            title: const Text('Hanzi Word Wheels', style: boldDrawerTitle),
            subtitle:
                const Text('Word Builder & Radicals (450+ Words • বাংলা)'),
            onTap: () {
              Navigator.pop(context);
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) =>
                      HanziWordWheelsScreen(appState: widget.appState),
                ),
              );
            },
          ),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.settings_rounded, color: kImperialRed),
            title: const Text('Settings', style: boldDrawerTitle),
            subtitle: const Text('Voice, Widget Topics, Theme & Storage'),
            onTap: () {
              Navigator.pop(context);
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => SettingsScreen(appState: widget.appState),
                ),
              );
            },
          ),
          ListTile(
            leading: const Icon(Icons.info_outline_rounded, color: kImperialRed),
            title: const Text('About', style: boldDrawerTitle),
            subtitle: const Text('How to Use, Mentors & Developer Note'),
            onTap: () {
              Navigator.pop(context);
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => AboutScreen(appState: widget.appState),
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}

// ============================================================================
// 7B. HSK 1–4B DIALOGUES SCREEN (WITH QUICK LAYER TOGGLE & GLOBAL AUDIO TOGGLE)
// ============================================================================

class DialogueCourseScreen extends StatefulWidget {
  final String levelTitle;
  final List<DialogueChapter> chapters;
  final AppState appState;

  const DialogueCourseScreen({
    super.key,
    required this.levelTitle,
    required this.chapters,
    required this.appState,
  });

  @override
  State<DialogueCourseScreen> createState() => _DialogueCourseScreenState();
}

class _DialogueCourseScreenState extends State<DialogueCourseScreen> {
  int _selectedChapterIdx = 0;
  final ScrollController _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _selectChapter(int index) {
    if (_selectedChapterIdx == index) {
      if (_scrollController.hasClients) {
        _scrollController.animateTo(
          0,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
        );
      }
      return;
    }
    setState(() {
      _selectedChapterIdx = index;
    });
    if (_scrollController.hasClients) {
      _scrollController.jumpTo(0);
    }
  }

  void _openDisplayOptionsSheet(BuildContext context) {
    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) {
        return AnimatedBuilder(
          animation: widget.appState,
          builder: (_, __) {
            final isDark = widget.appState.isDarkMode;
            return SafeArea(
              child: Container(
                padding: const EdgeInsets.fromLTRB(18, 12, 18, 16),
                decoration: BoxDecoration(
                  color: isDark ? kNightCard : const Color(0xFFFFFBF2),
                  borderRadius:
                      const BorderRadius.vertical(top: Radius.circular(22)),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Center(
                      child: Container(
                        width: 40,
                        height: 4,
                        margin: const EdgeInsets.only(bottom: 12),
                        decoration: BoxDecoration(
                          color: Colors.grey.withValues(alpha: 0.4),
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ),
                    ),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Row(
                          children: [
                            const Icon(Icons.tune_rounded,
                                color: kImperialRed, size: 20),
                            const SizedBox(width: 8),
                            Text(
                              'Dialogue Display Options',
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.bold,
                                color: isDark
                                    ? Colors.white
                                    : const Color(0xFF4A070B),
                              ),
                            ),
                          ],
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(Icons.close_rounded),
                          onPressed: () => Navigator.pop(ctx),
                        ),
                      ],
                    ),
                    const Divider(),
                    SwitchListTile(
                      dense: true,
                      activeColor: kImperialRed,
                      title: const Text(
                        'Show Pinyin & Pronunciation',
                        style: TextStyle(fontWeight: FontWeight.w600),
                      ),
                      value: widget.appState.dialogueShowPinyin,
                      onChanged: widget.appState.setDialogueShowPinyin,
                    ),
                    SwitchListTile(
                      dense: true,
                      activeColor: kImperialRed,
                      title: const Text(
                        'Show Bangla & English Meaning',
                        style: TextStyle(fontWeight: FontWeight.w600),
                      ),
                      value: widget.appState.dialogueShowMeaning,
                      onChanged: widget.appState.setDialogueShowMeaning,
                    ),
                    SwitchListTile(
                      dense: true,
                      activeColor: kImperialRed,
                      title: const Text(
                        'Show Word-by-Word (শব্দে শব্দে)',
                        style: TextStyle(fontWeight: FontWeight.w600),
                      ),
                      value: widget.appState.dialogueShowWordByWord,
                      onChanged: widget.appState.setDialogueShowWordByWord,
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.appState,
      builder: (context, _) {
        final isDark = widget.appState.isDarkMode;
        final showPinyin = widget.appState.dialogueShowPinyin;
        final showMeaning = widget.appState.dialogueShowMeaning;
        final showWordByWord = widget.appState.dialogueShowWordByWord;

        if (widget.chapters.isEmpty) {
          return Scaffold(
            appBar: AppBar(
              title: Text(widget.levelTitle),
              actions: const [GlobalAudioToggleIcon()],
            ),
            body: const Center(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: Text(
                  'Dialogue JSON file not loaded yet. Check pubspec.yaml assets.',
                  textAlign: TextAlign.center,
                ),
              ),
            ),
          );
        }

        final chapter = widget.chapters[
            _selectedChapterIdx.clamp(0, widget.chapters.length - 1)];

        return Scaffold(
          appBar: AppBar(
            title: Text(widget.levelTitle),
            actions: [
              IconButton(
                tooltip: 'Dialogue Display Options',
                icon: const Icon(Icons.tune_rounded),
                onPressed: () => _openDisplayOptionsSheet(context),
              ),
              const GlobalAudioToggleIcon(),
            ],
          ),
          body: Column(
            children: [
              SizedBox(
                height: 48,
                child: ListView.separated(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  scrollDirection: Axis.horizontal,
                  itemCount: widget.chapters.length,
                  separatorBuilder: (_, __) => const SizedBox(width: 8),
                  itemBuilder: (_, i) {
                    final c = widget.chapters[i];
                    final selected = i == _selectedChapterIdx;
                    return ChoiceChip(
                      label: Text('অধ্যায় ${c.chapter}'),
                      selected: selected,
                      onSelected: (_) => _selectChapter(i),
                    );
                  },
                ),
              ),
              Expanded(
                child: ListView.builder(
                  key: ValueKey('chapter_list_${chapter.chapter}'),
                  controller: _scrollController,
                  padding: const EdgeInsets.fromLTRB(14, 6, 14, 24),
                  itemCount: chapter.lessons.length + 1,
                  itemBuilder: (_, index) {
                    if (index == 0) {
                      return Container(
                        width: double.infinity,
                        margin: const EdgeInsets.only(bottom: 14),
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 12),
                        decoration: BoxDecoration(
                          color: isDark ? kNightCard : const Color(0xFFFFEFEF),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: kImperialRed.withValues(alpha: 0.25),
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              chapter.title,
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.bold,
                                color: isDark
                                    ? const Color(0xFFEF5350)
                                    : kImperialRed,
                              ),
                            ),
                            if (chapter.subtitle.isNotEmpty) ...[
                              const SizedBox(height: 3),
                              Text(
                                chapter.subtitle,
                                style: TextStyle(
                                  fontSize: 13,
                                  color: isDark ? Colors.white70 : Colors.black87,
                                ),
                              ),
                            ],
                          ],
                        ),
                      );
                    }

                    final lesson = chapter.lessons[index - 1];
                    return Container(
                      margin: const EdgeInsets.only(bottom: 16),
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: isDark ? kNightCard : Colors.white,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(
                          color: isDark
                              ? Colors.white12
                              : kImperialRed.withValues(alpha: 0.28),
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            lesson.lessonTitle,
                            style: const TextStyle(
                              fontSize: 15.5,
                              fontWeight: FontWeight.bold,
                              color: kImperialRed,
                            ),
                          ),
                          if (lesson.newWords.isNotEmpty) ...[
                            const SizedBox(height: 10),
                            Container(
                              width: double.infinity,
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: isDark
                                    ? Colors.black26
                                    : const Color(0xFFFDF8EE),
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: kImperialGold.withValues(alpha: 0.5),
                                ),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Row(
                                    children: [
                                      Icon(Icons.volume_up_rounded,
                                          size: 15, color: kImperialRed),
                                      SizedBox(width: 5),
                                      Text(
                                        'New Words (Tap any card to listen):',
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.bold,
                                          color: kImperialRed,
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 6),
                                  Wrap(
                                    spacing: 8,
                                    runSpacing: 8,
                                    children: lesson.newWords.map((nw) {
                                      final posColor =
                                          PosColorHelper.getHanziColor(
                                        nw.posType,
                                        isDark: isDark,
                                        enableHighlight: true,
                                      );
                                      return Material(
                                        color:
                                            isDark ? kNightCard : Colors.white,
                                        borderRadius: BorderRadius.circular(10),
                                        child: InkWell(
                                          borderRadius:
                                              BorderRadius.circular(10),
                                          onTap: () => TtsService.instance
                                              .speak(nw.hanzi),
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(
                                                horizontal: 10, vertical: 6),
                                            decoration: BoxDecoration(
                                              borderRadius:
                                                  BorderRadius.circular(10),
                                              border: Border.all(
                                                color: isDark
                                                    ? Colors.white12
                                                    : Colors.black12,
                                              ),
                                            ),
                                            child: RichText(
                                              text: TextSpan(
                                                style: TextStyle(
                                                  fontSize: 12.5,
                                                  fontWeight: FontWeight.w600,
                                                  color: isDark
                                                      ? Colors.white
                                                      : Colors.black87,
                                                ),
                                                children: [
                                                  TextSpan(
                                                    text: nw.hanzi,
                                                    style: TextStyle(
                                                      fontSize: 14,
                                                      fontWeight:
                                                          FontWeight.bold,
                                                      color: posColor,
                                                    ),
                                                  ),
                                                  if (showPinyin)
                                                    TextSpan(
                                                      text:
                                                          ' (${nw.pinyin} • ${nw.pron})',
                                                    ),
                                                  if (showMeaning)
                                                    TextSpan(
                                                      text: nw.en.isNotEmpty
                                                          ? ' — ${nw.bn} [${nw.en}]'
                                                          : ' — ${nw.bn}',
                                                    ),
                                                ],
                                              ),
                                            ),
                                          ),
                                        ),
                                      );
                                    }).toList(),
                                  ),
                                ],
                              ),
                            ),
                          ],
                          const SizedBox(height: 12),
                          ...lesson.dialogues.map((d) => Container(
                                margin: const EdgeInsets.only(bottom: 10),
                                padding: const EdgeInsets.all(11),
                                decoration: BoxDecoration(
                                  color: isDark
                                      ? const Color(0xFF242424)
                                      : const Color(0xFFFAF7F2),
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 8, vertical: 4),
                                      decoration: BoxDecoration(
                                        color: (d.speaker == 'A' ||
                                                d.speaker == '小丽' ||
                                                d.speaker == '周太太')
                                            ? kImperialRed
                                            : const Color(0xFF2E7D32),
                                        borderRadius: BorderRadius.circular(10),
                                      ),
                                      child: Text(
                                        d.speaker,
                                        style: const TextStyle(
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.bold,
                                          color: Colors.white,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            d.hanzi,
                                            style: const TextStyle(
                                              fontSize: 18,
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                          if (showPinyin) ...[
                                            const SizedBox(height: 2),
                                            Text(
                                              '${d.pinyin}  (${d.pron})',
                                              style: TextStyle(
                                                fontSize: 13.5,
                                                fontWeight: FontWeight.w600,
                                                color: isDark
                                                    ? const Color(0xFFEF5350)
                                                    : kImperialRed,
                                              ),
                                            ),
                                          ],
                                          if (showMeaning) ...[
                                            const SizedBox(height: 3),
                                            Text(
                                              d.bn,
                                              style: const TextStyle(
                                                fontSize: 14,
                                                fontWeight: FontWeight.bold,
                                              ),
                                            ),
                                            if (d.en.isNotEmpty) ...[
                                              const SizedBox(height: 2),
                                              Text(
                                                d.en,
                                                style: TextStyle(
                                                  fontSize: 12.5,
                                                  color: isDark
                                                      ? Colors.white70
                                                      : Colors.black87,
                                                ),
                                              ),
                                            ],
                                          ],
                                          if (showWordByWord &&
                                              d.wordByWord.isNotEmpty) ...[
                                            const SizedBox(height: 4),
                                            Text(
                                              'শব্দে শব্দে: ${d.wordByWord}',
                                              style: TextStyle(
                                                fontSize: 12,
                                                color: isDark
                                                    ? Colors.white60
                                                    : Colors.black54,
                                              ),
                                            ),
                                          ],
                                        ],
                                      ),
                                    ),
                                    IconButton(
                                      tooltip: 'Speak Dialogue Line',
                                      visualDensity: VisualDensity.compact,
                                      icon: const Icon(
                                        Icons.volume_up_rounded,
                                        color: kImperialRed,
                                        size: 22,
                                      ),
                                      onPressed: () =>
                                          TtsService.instance.speak(d.hanzi),
                                    ),
                                  ],
                                ),
                              )),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

// ============================================================================
// 7C. PINYIN CHART (5 TABS) & STANDALONE LISTENING TONE QUIZ (1,200+ WORDS)
// ============================================================================

class PinyinChartScreen extends StatefulWidget {
  final PinyinChartData? chartData;
  final PinyinTonesMasteryData? tonesData;
  final AppState appState;

  const PinyinChartScreen({
    super.key,
    required this.chartData,
    required this.tonesData,
    required this.appState,
  });

  @override
  State<PinyinChartScreen> createState() => _PinyinChartScreenState();
}

class _PinyinChartScreenState extends State<PinyinChartScreen> {
  static const Map<String, String> _syllableToHanzi = {
    'ba': '八', 'pa': '怕', 'ma': '妈', 'fa': '发',
    'da': '大', 'ta': '他', 'na': '那', 'la': '拉',
    'ga': '嘎', 'ka': '卡', 'ha': '哈',
    'zha': '扎', 'cha': '茶', 'sha': '沙',
    'za': '杂', 'ca': '擦', 'sa': '撒',
    'bo': '波', 'po': '坡', 'mo': '摸', 'fo': '佛',
    'de': '的', 'te': '特', 'ne': '呢', 'le': '乐',
    'ge': '哥', 'ke': '科', 'he': '喝',
    'zhe': '这', 'che': '车', 'she': '社', 're': '热',
    'ze': '则', 'ce': '测', 'se': '色',
    'bi': '比', 'pi': '皮', 'mi': '米',
    'di': '地', 'ti': '体', 'ni': '你', 'li': '里',
    'ji': '机', 'qi': '七', 'xi': '西',
    'zhi': '知', 'chi': '吃', 'shi': '是', 'ri': '日',
    'zi': '字', 'ci': '次', 'si': '四',
    'bu': '不', 'pu': '普', 'mu': '木', 'fu': '父',
    'du': '读', 'tu': '土', 'nu': '努', 'lu': '路',
    'gu': '古', 'ku': '苦', 'hu': '湖',
    'zhu': '住', 'chu': '出', 'shu': '书', 'ru': '入',
    'zu': '组', 'cu': '醋', 'su': '素',
    'ju': '居', 'qu': '去', 'xu': '需',
    'nü': '女', 'lü': '绿',
    'a': '啊', 'o': '哦', 'e': '饿', 'i': '衣', 'u': '五', 'ü': '鱼',
    'ai': '爱', 'ei': '诶', 'ui': '水', 'ao': '奥', 'ou': '欧', 'iu': '六',
    'ie': '也', 'üe': '月', 'er': '二',
    'an': '安', 'en': '恩', 'in': '音', 'un': '文', 'ün': '云',
    'ang': '昂', 'eng': '灯', 'ing': '英', 'ong': '中',
    'b': '波', 'p': '坡', 'm': '摸', 'f': '佛',
    'd': '得', 't': '特', 'n': '讷', 'l': '勒',
    'g': '哥', 'k': '科', 'h': '喝',
    'j': '基', 'q': '欺', 'x': '希',
    'zh': '知', 'ch': '蚩', 'sh': '诗', 'r': '日',
    'z': '资', 'c': '雌', 's': '思',
    'y': '衣', 'w': '乌',
  };

  void _speakPinyin(String rawCode) {
    final clean = stripPinyinTones(rawCode);
    final mapped =
        _syllableToHanzi[rawCode.toLowerCase()] ?? _syllableToHanzi[clean];
    TtsService.instance.speak(mapped ?? rawCode);
  }

  @override
  Widget build(BuildContext context) {
    final isDark = widget.appState.isDarkMode;

    if (widget.chartData == null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Pinyin, Tones & Pitch Mastery')),
        body: const Center(
          child: Padding(
            padding: EdgeInsets.all(24),
            child: Text(
              'Please ensure assets/vocab/pinyin_chart.json is listed in pubspec.yaml.',
              textAlign: TextAlign.center,
            ),
          ),
        ),
      );
    }

    final data = widget.chartData!;
    final tonesData = widget.tonesData;

    return DefaultTabController(
      length: 5,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Pinyin & Tones Mastery'),
          bottom: const TabBar(
            isScrollable: true,
            labelColor: Colors.white,
            unselectedLabelColor: Colors.white70,
            indicatorColor: Colors.amber,
            tabs: [
              Tab(text: 'Combinations'),
              Tab(text: '21 Initials'),
              Tab(text: '36 Finals'),
              Tab(text: 'Pitch & Sandhi'),
              Tab(text: 'Minimal Pairs'),
            ],
          ),
        ),
        body: TabBarView(
          children: [
            // TAB 1: COMBINATIONS
            ListView.builder(
              padding: const EdgeInsets.all(14),
              itemCount: data.combinations.length,
              itemBuilder: (_, i) {
                final grp = data.combinations[i];
                return Container(
                  margin: const EdgeInsets.only(bottom: 12),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: isDark ? kNightCard : Colors.white,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: isDark
                          ? Colors.white12
                          : kImperialRed.withValues(alpha: 0.25),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          InkWell(
                            borderRadius: BorderRadius.circular(16),
                            onTap: () => _speakPinyin(grp.initial),
                            child: CircleAvatar(
                              radius: 16,
                              backgroundColor: kImperialRed,
                              foregroundColor: Colors.white,
                              child: Text(
                                grp.initial,
                                style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 13,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'Initial "${grp.initial}" (${grp.initialBn}) • Tap tiles to listen',
                              style: const TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.bold,
                                color: kImperialRed,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: grp.syllables
                            .map((s) => Material(
                                  color: isDark
                                      ? Colors.black26
                                      : const Color(0xFFFDF8EE),
                                  borderRadius: BorderRadius.circular(10),
                                  child: InkWell(
                                    borderRadius: BorderRadius.circular(10),
                                    onTap: () => _speakPinyin(s.pinyin),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 10, vertical: 6),
                                      decoration: BoxDecoration(
                                        borderRadius: BorderRadius.circular(10),
                                        border: Border.all(
                                          color: kImperialGold.withValues(
                                              alpha: 0.45),
                                        ),
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Text(
                                            '${s.pinyin} (${s.bnPron})',
                                            style: const TextStyle(
                                              fontSize: 13,
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                          const SizedBox(width: 4),
                                          const Icon(
                                            Icons.volume_up_rounded,
                                            size: 14,
                                            color: kImperialRed,
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ))
                            .toList(),
                      ),
                    ],
                  ),
                );
              },
            ),

            // TAB 2: 21 INITIALS
            ListView.builder(
              padding: const EdgeInsets.all(14),
              itemCount: data.initials.length,
              itemBuilder: (_, i) {
                final item = data.initials[i];
                return Card(
                  margin: const EdgeInsets.only(bottom: 8),
                  child: ListTile(
                    onTap: () => _speakPinyin(item.code),
                    leading: CircleAvatar(
                      backgroundColor: kImperialRed,
                      foregroundColor: Colors.white,
                      child: Text(
                        item.code,
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                    ),
                    title: Text(
                      '${item.code}  →  উচ্চারণ: ${item.bnPron}',
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    subtitle: Text(item.detail),
                    trailing: const Icon(Icons.volume_up_rounded,
                        color: kImperialRed),
                  ),
                );
              },
            ),

            // TAB 3: 36 FINALS
            ListView.builder(
              padding: const EdgeInsets.all(14),
              itemCount: data.finals.length,
              itemBuilder: (_, i) {
                final item = data.finals[i];
                return Card(
                  margin: const EdgeInsets.only(bottom: 8),
                  child: ListTile(
                    onTap: () => _speakPinyin(item.code),
                    leading: CircleAvatar(
                      backgroundColor: kImperialDeepRed,
                      foregroundColor: Colors.white,
                      child: Text(
                        item.code,
                        style: const TextStyle(
                            fontSize: 12, fontWeight: FontWeight.bold),
                      ),
                    ),
                    title: Text(
                      '${item.code}  →  উচ্চারণ: ${item.bnPron}',
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    subtitle: Text('উদাহরণ: ${item.detail}'),
                    trailing: const Icon(Icons.volume_up_rounded,
                        color: kImperialRed),
                  ),
                );
              },
            ),

            // TAB 4: PITCH CHART & TONE SANDHI RULES
            _buildPitchAndSandhiTab(tonesData, data, isDark),

            // TAB 5: MINIMAL PAIRS (25 Tone Quartets)
            _buildMinimalPairsTab(tonesData, isDark),
          ],
        ),
      ),
    );
  }

  Widget _buildMinimalPairsTab(PinyinTonesMasteryData? tonesData, bool isDark) {
    final pairs = tonesData?.minimalPairs ?? [];
    if (pairs.isEmpty) {
      return const Center(
        child: Text('Minimal Pairs data not found in pinyin_tones.json'),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.all(14),
      itemCount: pairs.length,
      itemBuilder: (_, i) {
        final grp = pairs[i];
        return Container(
          margin: const EdgeInsets.only(bottom: 14),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: isDark ? kNightCard : Colors.white,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: isDark
                  ? Colors.white12
                  : kImperialRed.withValues(alpha: 0.28),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: kImperialRed,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      '${grp.base.toUpperCase()} (${grp.pron})',
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 13.5,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      'Tap any tone card to compare voice & meaning',
                      style: TextStyle(fontSize: 12, color: Colors.grey),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              GridView.builder(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                itemCount: grp.items.length,
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 2,
                  mainAxisSpacing: 8,
                  crossAxisSpacing: 8,
                  childAspectRatio: 1.65,
                ),
                itemBuilder: (_, idx) {
                  final item = grp.items[idx];
                  return InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () => TtsService.instance.speak(item.hanzi),
                    child: Container(
                      padding: const EdgeInsets.all(9),
                      decoration: BoxDecoration(
                        color: isDark
                            ? Colors.black26
                            : const Color(0xFFFDF8EE),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: kImperialGold.withValues(alpha: 0.55),
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Row(
                                children: [
                                  Text(
                                    item.hanzi,
                                    style: const TextStyle(
                                      fontSize: 20,
                                      fontWeight: FontWeight.bold,
                                      color: kImperialRed,
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    item.pinyin,
                                    style: const TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ],
                              ),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 6, vertical: 2),
                                decoration: BoxDecoration(
                                  color: kImperialRed.withValues(alpha: 0.14),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  'T${item.tone}',
                                  style: const TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold,
                                    color: kImperialRed,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          Text(
                            '${item.bn} (${item.en})',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: isDark ? Colors.white70 : Colors.black87,
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildPitchAndSandhiTab(
    PinyinTonesMasteryData? tonesData,
    PinyinChartData data,
    bool isDark,
  ) {
    final pitchList = tonesData?.pitchChart ?? [];
    final sandhiList = tonesData?.toneSandhi ?? [];

    return ListView(
      padding: const EdgeInsets.all(14),
      children: [
        const Text(
          '4 Mandarin Tones + Neutral Tone Pitch Chart',
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.bold,
            color: kImperialRed,
          ),
        ),
        const SizedBox(height: 8),
        if (pitchList.isNotEmpty)
          ...pitchList.map((pt) => Card(
                margin: const EdgeInsets.only(bottom: 10),
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Expanded(
                            child: Text(
                              '${pt.bnName} (${pt.mark})',
                              style: const TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 14.5,
                                color: kImperialRed,
                              ),
                            ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 8, vertical: 2),
                            decoration: BoxDecoration(
                              color: kImperialRed.withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Text(
                              'Pitch: ${pt.pitchContour}',
                              style: const TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 12,
                                color: kImperialRed,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        pt.description,
                        style: const TextStyle(fontSize: 12.5, height: 1.4),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: pt.examples
                            .map((ex) => ActionChip(
                                  avatar: const Icon(Icons.volume_up_rounded,
                                      size: 15, color: kImperialRed),
                                  label: Text(
                                      '${ex.hanzi} (${ex.pinyin}) • ${ex.bn}'),
                                  onPressed: () =>
                                      TtsService.instance.speak(ex.hanzi),
                                ))
                            .toList(),
                      ),
                    ],
                  ),
                ),
              ))
        else
          ...data.tones.map((t) => Card(
                margin: const EdgeInsets.only(bottom: 8),
                child: ListTile(
                  onTap: () => TtsService.instance.speak(t.example),
                  title: Text(
                    '${t.tone}: ${t.example} — ${t.bnMeaning}',
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                  subtitle: Text(t.pitch),
                  trailing:
                      const Icon(Icons.volume_up_rounded, color: kImperialRed),
                ),
              )),
        const SizedBox(height: 14),
        const Text(
          'Tone Sandhi Rules (টোন পরিবর্তনের নিয়ম)',
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.bold,
            color: kImperialRed,
          ),
        ),
        const SizedBox(height: 8),
        ...sandhiList.map((sr) => Card(
              margin: const EdgeInsets.only(bottom: 10),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      sr.title,
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 14.5,
                        color: kImperialRed,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      sr.rule,
                      style: const TextStyle(fontSize: 12.5, height: 1.4),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: sr.examples
                          .map((ex) => ActionChip(
                                avatar: const Icon(Icons.volume_up_rounded,
                                    size: 15, color: kImperialRed),
                                label: Text(
                                    '${ex.hanzi}: ${ex.writtenPinyin} → ${ex.spokenPinyin} (${ex.bn})'),
                                onPressed: () =>
                                    TtsService.instance.speak(ex.hanzi),
                              ))
                          .toList(),
                    ),
                  ],
                ),
              ),
            )),
      ],
    );
  }
}

// ============================================================================
// STANDALONE LISTENING & TONE QUIZ SCREEN (CORE 100 + HSK 1–6 + WORD WHEELS)
// ============================================================================

enum _QuizOrderMode { forward, reverse, random }

class ToneQuizScreen extends StatefulWidget {
  final PinyinTonesMasteryData? tonesData;
  final AppState appState;

  const ToneQuizScreen({
    super.key,
    required this.tonesData,
    required this.appState,
  });

  @override
  State<ToneQuizScreen> createState() => _ToneQuizScreenState();
}

class _ToneQuizScreenState extends State<ToneQuizScreen> {
  static const List _decks = [
    {'id': 'all_words', 'label': 'All (HSK 1–6 + Wheels)'},
    {'id': 'core_100', 'label': 'Core 100'},
    {'id': 'word_wheels', 'label': 'Word Wheels (200)'},
    {'id': 'hsk1', 'label': 'HSK 1'},
    {'id': 'hsk2', 'label': 'HSK 2'},
    {'id': 'hsk3', 'label': 'HSK 3'},
    {'id': 'hsk4_a', 'label': 'HSK 4A'},
    {'id': 'hsk4_b', 'label': 'HSK 4B'},
    {'id': 'hsk5_a', 'label': 'HSK 5A'},
    {'id': 'hsk5_b', 'label': 'HSK 5B'},
    {'id': 'hsk6_a', 'label': 'HSK 6A'},
    {'id': 'hsk6_b', 'label': 'HSK 6B'},
  ];

  String _selectedDeck = 'all_words';
  _QuizOrderMode _orderMode = _QuizOrderMode.forward;
  bool _isLoadingDeck = true;
  bool _revealWordBeforeAnswer = false;

  List<ToneQuizQuestion> _activeQuestions = [];
  int _currentIndex = 0;
  int _score = 0;
  String? _selectedAnswer;
  bool _completed = false;

  final TextEditingController _jumpController = TextEditingController();
  final ScrollController _slideBarController = ScrollController();

  @override
  void initState() {
    super.initState();
    _initDeckAndProgress();
  }

  @override
  void dispose() {
    _jumpController.dispose();
    _slideBarController.dispose();
    super.dispose();
  }

  Future<void> _initDeckAndProgress() async {
    final prefs = await SharedPreferences.getInstance();
    final savedDeck = prefs.getString('tone_quiz_selected_deck') ?? 'all_words';
    _selectedDeck = savedDeck;
    await _loadDeck(savedDeck, restoreIndex: true);
  }

  Future<List<ToneQuizQuestion>> _loadWordsFromAssets(
      List<String> assetPaths, String levelTag) async {
    final list = <ToneQuizQuestion>[];
    int runningId = 1;
    for (final path in assetPaths) {
      try {
        final raw = await rootBundle.loadString(path);
        final decoded = jsonDecode(raw) as Map<String, dynamic>;
        final groups = (decoded['groups'] as List<dynamic>? ?? []);
        for (final g in groups) {
          final words =
              ((g as Map<String, dynamic>)['words'] as List<dynamic>? ?? []);
          for (final w in words) {
            final wm = w as Map<String, dynamic>;
            final hanzi = (wm['hanzi'] ?? '').toString().trim();
            final pinyin = (wm['pinyin'] ?? '').toString().trim();
            if (hanzi.isEmpty || pinyin.isEmpty) continue;
            final bn = (wm['bn'] ?? '').toString().trim();
            final en = (wm['en'] ?? '').toString().trim();
            final pron = (wm['pron'] ?? '').toString().trim();

            final options = _generateToneDistractors(pinyin, runningId);
            list.add(
              ToneQuizQuestion(
                id: runningId++,
                hanzi: hanzi,
                pinyin: pinyin,
                pron: pron,
                tone: levelTag,
                bn: bn.isNotEmpty ? bn : en,
                en: en,
                options: options,
              ),
            );
          }
        }
      } catch (_) {}
    }
    return list;
  }

  Future<List<ToneQuizQuestion>> _loadWordWheelsFromAsset(int startId) async {
    final list = <ToneQuizQuestion>[];
    int runningId = startId;
    try {
      final raw = await rootBundle.loadString('assets/vocab/word_wheels.json');
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final categories = (decoded['categories'] as List<dynamic>? ?? []);
      for (final cat in categories) {
        final charts =
            ((cat as Map<String, dynamic>)['charts'] as List<dynamic>? ?? []);
        for (final chart in charts) {
          final items =
              ((chart as Map<String, dynamic>)['items'] as List<dynamic>? ?? []);
          for (final item in items) {
            final m = item as Map<String, dynamic>;
            final hanzi = (m['word'] ?? '').toString().trim();
            final pinyin = (m['pinyin'] ?? '').toString().trim();
            if (hanzi.isEmpty || pinyin.isEmpty) continue;
            final bn = (m['bn'] ?? '').toString().trim();
            final en = (m['en'] ?? '').toString().trim();
            final formula = (m['formula'] ?? '').toString().trim();

            final options = _generateToneDistractors(pinyin, runningId);
            list.add(
              ToneQuizQuestion(
                id: runningId++,
                hanzi: hanzi,
                pinyin: pinyin,
                pron: formula,
                tone: 'Word Wheel',
                bn: bn.isNotEmpty ? bn : en,
                en: en,
                options: options,
              ),
            );
          }
        }
      }
    } catch (_) {}
    return list;
  }

  static List<String> _generateToneDistractors(String correctPinyin, int seed) {
    const toneGroups = <List<String>>[
      ['ā', 'á', 'ǎ', 'à'],
      ['ē', 'é', 'ě', 'è'],
      ['ī', 'í', 'ǐ', 'ì'],
      ['ō', 'ó', 'ǒ', 'ò'],
      ['ū', 'ú', 'ǔ', 'ù'],
      ['ǖ', 'ǘ', 'ǚ', 'ǜ'],
      ['Ā', 'Á', 'Ǎ', 'À'],
      ['Ē', 'É', 'Ě', 'È'],
      ['Ī', 'Í', 'Ǐ', 'Ì'],
      ['Ō', 'Ó', 'Ǒ', 'Ò'],
      ['Ū', 'Ú', 'Ǔ', 'Ù'],
    ];

    String shiftTone(String input, int offset) {
      final buf = StringBuffer();
      bool changed = false;
      for (int i = 0; i < input.length; i++) {
        final ch = input[i];
        bool replaced = false;
        for (final grp in toneGroups) {
          final pos = grp.indexOf(ch);
          if (pos != -1) {
            buf.write(grp[(pos + offset) % 4]);
            replaced = true;
            changed = true;
            break;
          }
        }
        if (!replaced) buf.write(ch);
      }
      if (!changed) {
        const vowelMap = {
          'a': ['ā', 'á', 'ǎ', 'à'],
          'e': ['ē', 'é', 'ě', 'è'],
          'i': ['ī', 'í', 'ǐ', 'ì'],
          'o': ['ō', 'ó', 'ǒ', 'ò'],
          'u': ['ū', 'ú', 'ǔ', 'ù'],
        };
        final chars = input.split('');
        for (int i = 0; i < chars.length; i++) {
          final lower = chars[i].toLowerCase();
          if (vowelMap.containsKey(lower)) {
            chars[i] = vowelMap[lower]![offset % 4];
            break;
          }
        }
        return chars.join();
      }
      return buf.toString();
    }

    final variants = <String>{correctPinyin};
    for (int step = 1; step <= 3; step++) {
      final cand = shiftTone(correctPinyin, step);
      if (cand != correctPinyin) variants.add(cand);
    }
    int extra = 1;
    while (variants.length < 4) {
      variants.add('$correctPinyin ($extra)');
      extra++;
    }

    final list = variants.take(4).toList();
    final rnd = math.Random(seed + correctPinyin.hashCode);
    list.shuffle(rnd);
    return list;
  }

  Future<void> _loadDeck(String deckId, {bool restoreIndex = true}) async {
    setState(() {
      _isLoadingDeck = true;
      _selectedAnswer = null;
      _completed = false;
    });

    List<ToneQuizQuestion> baseList = [];
    if (deckId == 'core_100') {
      baseList = List<ToneQuizQuestion>.from(
          widget.tonesData?.toneQuiz ?? const []);
    } else if (deckId == 'word_wheels') {
      baseList = await _loadWordWheelsFromAsset(1);
    } else if (deckId == 'hsk1') {
      baseList =
          await _loadWordsFromAssets(['assets/vocab/hsk1.json'], 'HSK 1');
    } else if (deckId == 'hsk2') {
      baseList =
          await _loadWordsFromAssets(['assets/vocab/hsk2.json'], 'HSK 2');
    } else if (deckId == 'hsk3') {
      baseList =
          await _loadWordsFromAssets(['assets/vocab/hsk3.json'], 'HSK 3');
    } else if (deckId == 'hsk4_a') {
      baseList =
          await _loadWordsFromAssets(['assets/vocab/hsk4_a.json'], 'HSK 4A');
    } else if (deckId == 'hsk4_b') {
      baseList =
          await _loadWordsFromAssets(['assets/vocab/hsk4_b.json'], 'HSK 4B');
    } else if (deckId == 'hsk5_a') {
      baseList =
          await _loadWordsFromAssets(['assets/vocab/hsk5_a.json'], 'HSK 5A');
    } else if (deckId == 'hsk5_b') {
      baseList =
          await _loadWordsFromAssets(['assets/vocab/hsk5_b.json'], 'HSK 5B');
    } else if (deckId == 'hsk6_a') {
      baseList =
          await _loadWordsFromAssets(['assets/vocab/hsk6_a.json'], 'HSK 6A');
    } else if (deckId == 'hsk6_b') {
      baseList =
          await _loadWordsFromAssets(['assets/vocab/hsk6_b.json'], 'HSK 6B');
    } else {
      final hskList = await _loadWordsFromAssets([
        'assets/vocab/hsk1.json',
        'assets/vocab/hsk2.json',
        'assets/vocab/hsk3.json',
        'assets/vocab/hsk4_a.json',
        'assets/vocab/hsk4_b.json',
        'assets/vocab/hsk5_a.json',
        'assets/vocab/hsk5_b.json',
        'assets/vocab/hsk6_a.json',
        'assets/vocab/hsk6_b.json',
      ], 'HSK 1–6');
      final wheelsList = await _loadWordWheelsFromAsset(hskList.length + 1);
      baseList = [...hskList, ...wheelsList];
    }

    if (_orderMode == _QuizOrderMode.reverse) {
      baseList = baseList.reversed.toList();
    } else if (_orderMode == _QuizOrderMode.random) {
      baseList.shuffle(math.Random());
    }

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('tone_quiz_selected_deck', deckId);

    int startIndex = 0;
    int savedScore = 0;
    if (restoreIndex &&
        _orderMode == _QuizOrderMode.forward &&
        baseList.isNotEmpty) {
      startIndex = (prefs.getInt('tone_quiz_idx_$deckId') ?? 0)
          .clamp(0, baseList.length - 1);
      savedScore = prefs.getInt('tone_quiz_score_$deckId') ?? 0;
    }

    if (!mounted) return;
    setState(() {
      _selectedDeck = deckId;
      _activeQuestions = baseList;
      _currentIndex = startIndex;
      _score = savedScore;
      _isLoadingDeck = false;
    });
    _scrollSlideBarToCurrent();
  }

  Future<void> _saveProgress() async {
    if (_orderMode != _QuizOrderMode.forward) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('tone_quiz_idx_$_selectedDeck', _currentIndex);
    await prefs.setInt('tone_quiz_score_$_selectedDeck', _score);
  }

  void _scrollSlideBarToCurrent() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_slideBarController.hasClients || _activeQuestions.isEmpty) return;
      final target = (_currentIndex * 54.0 - 110).clamp(
        0.0,
        _slideBarController.position.maxScrollExtent,
      );
      _slideBarController.animateTo(
        target,
        duration: const Duration(milliseconds: 240),
        curve: Curves.easeOut,
      );
    });
  }

  void _jumpToNumber() {
    final raw = _jumpController.text.trim();
    final numVal = int.tryParse(raw);
    if (numVal == null || numVal < 1 || numVal > _activeQuestions.length) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
              'Enter a valid number between 1 and ${_activeQuestions.length}'),
        ),
      );
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _currentIndex = numVal - 1;
      _selectedAnswer = null;
      _completed = false;
    });
    _saveProgress();
    _scrollSlideBarToCurrent();
    TtsService.instance.speak(_activeQuestions[_currentIndex].hanzi);
  }

  @override
  Widget build(BuildContext context) {
    final isDark = widget.appState.isDarkMode;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Listening & Tone Quiz'),
        actions: [
          IconButton(
            tooltip: _revealWordBeforeAnswer
                ? 'Hide Hanzi Before Answer'
                : 'Show Hanzi Before Answer',
            icon: Icon(
              _revealWordBeforeAnswer
                  ? Icons.visibility_rounded
                  : Icons.visibility_off_rounded,
            ),
            onPressed: () {
              setState(() {
                _revealWordBeforeAnswer = !_revealWordBeforeAnswer;
              });
            },
          ),
        ],
      ),
      body: Column(
        children: [
          Container(
            width: double.infinity,
            color: isDark ? kNightCard : const Color(0xFFFDF8EE),
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: _decks.map((d) {
                  final id = d['id']!;
                  final active = _selectedDeck == id;
                  return Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: ChoiceChip(
                      label: Text(
                        d['label']!,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.bold,
                          color: active ? Colors.white : null,
                        ),
                      ),
                      selected: active,
                      selectedColor: kImperialRed,
                      showCheckmark: false,
                      onSelected: (_) => _loadDeck(id, restoreIndex: true),
                    ),
                  );
                }).toList(),
              ),
            ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: isDark ? Colors.black26 : Colors.white,
              border: Border(
                bottom: BorderSide(
                  color: isDark ? Colors.white12 : Colors.black12,
                ),
              ),
            ),
            child: Row(
              children: [
                SegmentedButton<_QuizOrderMode>(
                  showSelectedIcon: false,
                  style: ButtonStyle(
                    visualDensity: VisualDensity.compact,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    padding: WidgetStateProperty.all(
                      const EdgeInsets.symmetric(horizontal: 8),
                    ),
                  ),
                  segments: const [
                    ButtonSegment(
                      value: _QuizOrderMode.forward,
                      label: Text('1→End', style: TextStyle(fontSize: 11.5)),
                    ),
                    ButtonSegment(
                      value: _QuizOrderMode.reverse,
                      label: Text('End→1', style: TextStyle(fontSize: 11.5)),
                    ),
                    ButtonSegment(
                      value: _QuizOrderMode.random,
                      label: Text('Random', style: TextStyle(fontSize: 11.5)),
                    ),
                  ],
                  selected: {_orderMode},
                  onSelectionChanged: (val) {
                    setState(() {
                      _orderMode = val.first;
                    });
                    _loadDeck(_selectedDeck,
                        restoreIndex: _orderMode == _QuizOrderMode.forward);
                  },
                ),
                const Spacer(),
                SizedBox(
                  width: 72,
                  height: 34,
                  child: TextField(
                    controller: _jumpController,
                    keyboardType: TextInputType.number,
                    onSubmitted: (_) => _jumpToNumber(),
                    style: const TextStyle(fontSize: 12.5),
                    decoration: InputDecoration(
                      hintText: 'Go #',
                      contentPadding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 0),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                SizedBox(
                  height: 34,
                  child: FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: kImperialRed,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                    onPressed: _jumpToNumber,
                    child: const Text('Go', style: TextStyle(fontSize: 12)),
                  ),
                ),
              ],
            ),
          ),
          if (!_isLoadingDeck && _activeQuestions.isNotEmpty)
            Container(
              height: 44,
              color: isDark ? kNightCard : const Color(0xFFFDF8EE),
              child: ListView.builder(
                controller: _slideBarController,
                scrollDirection: Axis.horizontal,
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                itemCount: _activeQuestions.length,
                itemBuilder: (_, idx) {
                  final isCurrent = idx == _currentIndex;
                  return Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () {
                        setState(() {
                          _currentIndex = idx;
                          _selectedAnswer = null;
                          _completed = false;
                        });
                        _saveProgress();
                        TtsService.instance
                            .speak(_activeQuestions[_currentIndex].hanzi);
                      },
                      child: Container(
                        width: 48,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: isCurrent
                              ? kImperialRed
                              : (isDark ? Colors.black38 : Colors.white),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: isCurrent
                                ? kImperialRed
                                : kImperialGold.withValues(alpha: 0.45),
                          ),
                        ),
                        child: Text(
                          '${idx + 1}',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            color: isCurrent ? Colors.white : null,
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          Expanded(
            child: _isLoadingDeck
                ? const Center(child: CircularProgressIndicator())
                : _activeQuestions.isEmpty
                    ? const Center(
                        child: Text('No vocabulary words found for this deck.'),
                      )
                    : _completed
                        ? _buildCompletedView()
                        : _buildQuestionCard(isDark),
          ),
        ],
      ),
    );
  }

  Widget _buildCompletedView() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.emoji_events_rounded,
                size: 64, color: kImperialGold),
            const SizedBox(height: 12),
            const Text(
              'Listening & Tone Quiz Completed!',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            Text(
              'Score: $_score / ${_activeQuestions.length}',
              style: const TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.bold,
                color: kImperialRed,
              ),
            ),
            const SizedBox(height: 20),
            FilledButton.icon(
              style: FilledButton.styleFrom(backgroundColor: kImperialRed),
              onPressed: () async {
                final prefs = await SharedPreferences.getInstance();
                await prefs.setInt('tone_quiz_idx_$_selectedDeck', 0);
                await prefs.setInt('tone_quiz_score_$_selectedDeck', 0);
                setState(() {
                  _currentIndex = 0;
                  _score = 0;
                  _selectedAnswer = null;
                  _completed = false;
                });
                _scrollSlideBarToCurrent();
              },
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('Restart From Beginning'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildQuestionCard(bool isDark) {
    final q =
        _activeQuestions[_currentIndex.clamp(0, _activeQuestions.length - 1)];
    final answered = _selectedAnswer != null;
    final showDetails = answered || _revealWordBeforeAnswer;

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              'Word ${_currentIndex + 1} of ${_activeQuestions.length}',
              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
            ),
            Row(
              children: [
                if (q.tone.isNotEmpty)
                  Container(
                    margin: const EdgeInsets.only(right: 6),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: kImperialGold.withValues(alpha: 0.22),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      q.tone,
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                    color: kImperialRed.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    'Score: $_score',
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      color: kImperialRed,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 14),
        Container(
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            color: isDark ? kNightCard : kWarmCream,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: kImperialGold.withValues(alpha: 0.65),
            ),
          ),
          child: Column(
            children: [
              const Text(
                'Tap speaker, listen carefully, and pick the exact tone:',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 14),
              InkWell(
                borderRadius: BorderRadius.circular(40),
                onTap: () => TtsService.instance.speak(q.hanzi),
                child: Container(
                  width: 72,
                  height: 72,
                  decoration: const BoxDecoration(
                    color: kImperialRed,
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.volume_up_rounded,
                    color: Colors.white,
                    size: 36,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              if (showDetails) ...[
                Text(
                  answered ? '${q.hanzi}  •  ${q.pinyin}' : q.hanzi,
                  style: const TextStyle(
                    fontSize: 24,
                    fontWeight: FontWeight.bold,
                    color: kImperialRed,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  q.pron.isNotEmpty
                      ? '${q.bn} (${q.en}) • ${q.pron}'
                      : '${q.bn} (${q.en})',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ] else ...[
                const Text(
                  '(Tap eye icon at top-right to preview word, or answer to reveal)',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12, color: Colors.grey),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 14),
        ...q.options.map((opt) {
          Color? tileColor;
          if (answered) {
            if (opt == q.pinyin) {
              tileColor = Colors.green.withValues(alpha: 0.22);
            } else if (opt == _selectedAnswer) {
              tileColor = kImperialRed.withValues(alpha: 0.22);
            }
          }
          return Container(
            margin: const EdgeInsets.only(bottom: 10),
            child: Material(
              color: tileColor ?? (isDark ? kNightCard : Colors.white),
              borderRadius: BorderRadius.circular(14),
              child: InkWell(
                borderRadius: BorderRadius.circular(14),
                onTap: answered
                    ? null
                    : () {
                        setState(() {
                          _selectedAnswer = opt;
                          if (opt == q.pinyin) _score++;
                        });
                        _saveProgress();
                      },
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: answered && opt == q.pinyin
                          ? Colors.green
                          : (isDark ? Colors.white12 : Colors.black12),
                      width: answered && opt == q.pinyin ? 1.8 : 1.0,
                    ),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        opt,
                        style: const TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      if (answered && opt == q.pinyin)
                        const Icon(Icons.check_circle_rounded,
                            color: Colors.green),
                      if (answered &&
                          opt == _selectedAnswer &&
                          opt != q.pinyin)
                        const Icon(Icons.cancel_rounded, color: kImperialRed),
                    ],
                  ),
                ),
              ),
            ),
          );
        }),
        const SizedBox(height: 6),
        Row(
          children: [
            if (_currentIndex > 0)
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: kImperialRed,
                    side: const BorderSide(color: kImperialRed),
                    padding: const EdgeInsets.symmetric(vertical: 13),
                  ),
                  onPressed: () {
                    setState(() {
                      _currentIndex--;
                      _selectedAnswer = null;
                    });
                    _saveProgress();
                    _scrollSlideBarToCurrent();
                    TtsService.instance
                        .speak(_activeQuestions[_currentIndex].hanzi);
                  },
                  icon: const Icon(Icons.arrow_back_rounded),
                  label: const Text('Previous'),
                ),
              ),
            if (_currentIndex > 0) const SizedBox(width: 10),
            Expanded(
              flex: 2,
              child: FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: kImperialRed,
                  padding: const EdgeInsets.symmetric(vertical: 13),
                ),
                onPressed: () {
                  setState(() {
                    if (_currentIndex < _activeQuestions.length - 1) {
                      _currentIndex++;
                      _selectedAnswer = null;
                      _saveProgress();
                      _scrollSlideBarToCurrent();
                      TtsService.instance
                          .speak(_activeQuestions[_currentIndex].hanzi);
                    } else {
                      _completed = true;
                    }
                  });
                },
                child: Text(
                  _currentIndex < _activeQuestions.length - 1
                      ? (answered ? 'Next Word →' : 'Skip / Next →')
                      : 'Finish Quiz',
                  style: const TextStyle(
                      fontWeight: FontWeight.bold, fontSize: 15),
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

// ============================================================================
// 7D. HANZI WORD WHEELS SCREEN (WORD BUILDER & CHARACTER RADICALS)
// ============================================================================

class HanziWordWheelsScreen extends StatefulWidget {
  final AppState appState;
  const HanziWordWheelsScreen({super.key, required this.appState});

  @override
  State<HanziWordWheelsScreen> createState() => _HanziWordWheelsScreenState();
}

class _HanziWordWheelsScreenState extends State<HanziWordWheelsScreen> {
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';
  int _selectedTabIndex = 0; // 0 = Word Builder, 1 = Character Radicals

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  List<WordWheelChart> _filterCharts(List<WordWheelChart> charts) {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return charts;
    final qClean = stripPinyinTones(q);

    return charts.where((c) {
      if (c.root.toLowerCase().contains(q)) return true;
      if (c.pinyin.toLowerCase().contains(q)) return true;
      if (qClean.isNotEmpty && stripPinyinTones(c.pinyin).contains(qClean)) {
        return true;
      }
      if (c.meaningEn.toLowerCase().contains(q)) return true;
      if (c.meaningBn.toLowerCase().contains(q)) return true;

      for (final item in c.items) {
        if (item.word.toLowerCase().contains(q)) return true;
        if (item.pinyin.toLowerCase().contains(q)) return true;
        if (qClean.isNotEmpty &&
            stripPinyinTones(item.pinyin).contains(qClean)) {
          return true;
        }
        if (item.en.toLowerCase().contains(q)) return true;
        if (item.bn.toLowerCase().contains(q)) return true;
      }
      return false;
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = widget.appState.isDarkMode;
    final categories = VocabRepository.instance.wordWheelCategories;

    if (categories.isEmpty) {
      return Scaffold(
        appBar: AppBar(title: const Text('Hanzi Word Wheels')),
        body: const Center(
          child: Padding(
            padding: EdgeInsets.all(24),
            child: Text(
              'Please ensure assets/vocab/word_wheels.json is added and listed in pubspec.yaml.',
              textAlign: TextAlign.center,
            ),
          ),
        ),
      );
    }

    final safeIdx = _selectedTabIndex.clamp(0, categories.length - 1);
    final activeCategory = categories[safeIdx];
    final filteredCharts = _filterCharts(activeCategory.charts);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Hanzi Word Wheels'),
      ),
      body: Column(
        children: [
          Container(
            color: isDark ? const Color(0xFF8E0000) : kImperialRed,
            padding: const EdgeInsets.fromLTRB(14, 4, 14, 12),
            child: TextField(
              controller: _searchCtrl,
              onChanged: (v) => setState(() => _query = v),
              style: TextStyle(color: isDark ? Colors.white : Colors.black87),
              decoration: InputDecoration(
                hintText: 'Search Hanzi, Pinyin, English or বাংলা অর্থ...',
                hintStyle: TextStyle(
                  fontSize: 13,
                  color: isDark ? Colors.white60 : Colors.black45,
                ),
                prefixIcon: const Icon(Icons.search_rounded),
                suffixIcon: _query.isNotEmpty
                    ? IconButton(
                        icon: const Icon(Icons.close_rounded),
                        onPressed: () {
                          _searchCtrl.clear();
                          setState(() => _query = '');
                        },
                      )
                    : null,
                filled: true,
                fillColor: isDark ? kNightCard : Colors.white,
                contentPadding: const EdgeInsets.symmetric(vertical: 8),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ),
          Container(
            width: double.infinity,
            color: isDark ? kNightCard : const Color(0xFFFDF8EE),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              children: List.generate(categories.length, (i) {
                final cat = categories[i];
                final selected = i == safeIdx;
                return Expanded(
                  child: Padding(
                    padding: EdgeInsets.only(right: i == 0 ? 8 : 0),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: () => setState(() => _selectedTabIndex = i),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            vertical: 9, horizontal: 10),
                        decoration: BoxDecoration(
                          color: selected
                              ? kImperialRed
                              : (isDark ? Colors.black26 : Colors.white),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: selected
                                ? kImperialRed
                                : kImperialGold.withValues(alpha: 0.6),
                          ),
                        ),
                        child: Column(
                          children: [
                            Text(
                              '${cat.titleBn} (${cat.charts.length})',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.bold,
                                color: selected ? Colors.white : kImperialRed,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              cat.titleEn,
                              style: TextStyle(
                                fontSize: 11,
                                color: selected
                                    ? Colors.white70
                                    : (isDark
                                        ? Colors.white60
                                        : Colors.black54),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              }),
            ),
          ),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
            color: isDark
                ? Colors.black26
                : kImperialGold.withValues(alpha: 0.14),
            child: Text(
              activeCategory.descriptionBn,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: isDark ? Colors.amber.shade200 : const Color(0xFF5D090E),
              ),
            ),
          ),
          Expanded(
            child: filteredCharts.isEmpty
                ? const Center(
                    child: Text('No matching Hanzi or word found.'),
                  )
                : GridView.builder(
                    padding: const EdgeInsets.all(14),
                    itemCount: filteredCharts.length,
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 2,
                      mainAxisSpacing: 12,
                      crossAxisSpacing: 12,
                      childAspectRatio: 1.04,
                    ),
                    itemBuilder: (_, idx) {
                      final chart = filteredCharts[idx];
                      final isRadical =
                          chart.categoryId == 'character_radicals';

                      return InkWell(
                        borderRadius: BorderRadius.circular(16),
                        onTap: () {
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => WordWheelDetailScreen(
                                chart: chart,
                                appState: widget.appState,
                              ),
                            ),
                          );
                        },
                        child: Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: isDark ? kNightCard : Colors.white,
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(
                              color: isDark
                                  ? Colors.white12
                                  : kImperialGold.withValues(alpha: 0.65),
                              width: 1.3,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.06),
                                blurRadius: 6,
                                offset: const Offset(0, 3),
                              ),
                            ],
                          ),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 7, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: isRadical
                                          ? Colors.teal.withValues(alpha: 0.14)
                                          : kImperialRed
                                              .withValues(alpha: 0.12),
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                    child: Text(
                                      isRadical ? 'Radical' : 'Builder',
                                      style: TextStyle(
                                        fontSize: 10,
                                        fontWeight: FontWeight.bold,
                                        color: isRadical
                                            ? Colors.teal
                                            : kImperialRed,
                                      ),
                                    ),
                                  ),
                                  Text(
                                    '${chart.items.length} words',
                                    style: const TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: Colors.grey,
                                    ),
                                  ),
                                ],
                              ),
                              Container(
                                width: 54,
                                height: 54,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  gradient: const LinearGradient(
                                    colors: [
                                      Color(0xFFC62828),
                                      Color(0xFF8E0000),
                                    ],
                                  ),
                                  border: Border.all(
                                    color: kImperialGold,
                                    width: 1.6,
                                  ),
                                ),
                                alignment: Alignment.center,
                                child: Text(
                                  chart.root,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: chart.root.length > 2
                                        ? 14
                                        : (chart.root.length == 2 ? 19 : 25),
                                    fontWeight: FontWeight.bold,
                                    color: Colors.white,
                                  ),
                                ),
                              ),
                              Column(
                                children: [
                                  Text(
                                    chart.pinyin,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.bold,
                                      color: kImperialRed,
                                    ),
                                  ),
                                  Text(
                                    chart.meaningBn.isNotEmpty
                                        ? chart.meaningBn
                                        : chart.meaningEn,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w600,
                                      color: isDark
                                          ? Colors.white70
                                          : Colors.black87,
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class WordWheelDetailScreen extends StatelessWidget {
  final WordWheelChart chart;
  final AppState appState;

  const WordWheelDetailScreen({
    super.key,
    required this.chart,
    required this.appState,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = appState.isDarkMode;

    return AnimatedBuilder(
      animation: appState,
      builder: (context, _) {
        return Scaffold(
          appBar: AppBar(
            title: Text('${chart.root} (${chart.pinyin})'),
          ),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              // Center Hub Root Card
              InkWell(
                borderRadius: BorderRadius.circular(20),
                onTap: () => TtsService.instance.speak(chart.root),
                child: Container(
                  padding: const EdgeInsets.all(18),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(20),
                    gradient: const LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [Color(0xFFB71C1C), Color(0xFF6A070D)],
                    ),
                    border: Border.all(color: kImperialGold, width: 1.8),
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: 68,
                        height: 68,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: const Color(0xFFFFF8E1),
                          border: Border.all(color: kImperialGold, width: 2),
                        ),
                        alignment: Alignment.center,
                        child: Text(
                          chart.root,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: chart.root.length > 2
                                ? 17
                                : (chart.root.length == 2 ? 23 : 32),
                            fontWeight: FontWeight.bold,
                            color: const Color(0xFF6A070D),
                          ),
                        ),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    chart.pinyin,
                                    style: const TextStyle(
                                      fontSize: 17,
                                      fontWeight: FontWeight.bold,
                                      color: Color(0xFFFFE082),
                                    ),
                                  ),
                                ),
                                const Icon(Icons.volume_up_rounded,
                                    color: Colors.white, size: 22),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Text(
                              chart.meaningBn,
                              style: const TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.bold,
                                color: Colors.white,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              chart.meaningEn,
                              style: const TextStyle(
                                fontSize: 12.5,
                                color: Colors.white70,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Text(
                'Connected Words (${chart.items.length}) • Tap to listen, ★ to save:',
                style: const TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.bold,
                  color: kImperialRed,
                ),
              ),
              const SizedBox(height: 10),
              ...chart.items.map((item) {
                final favKey = 'wheel_${chart.id}::${item.word}::${item.pinyin}';
                final isFav = appState.favoriteWordKeys.contains(favKey);

                return Container(
                  margin: const EdgeInsets.only(bottom: 10),
                  child: Material(
                    color: isDark ? kNightCard : Colors.white,
                    borderRadius: BorderRadius.circular(14),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(14),
                      onTap: () => TtsService.instance.speak(item.word),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 14, vertical: 11),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: isDark
                                ? Colors.white12
                                : kImperialGold.withValues(alpha: 0.55),
                          ),
                        ),
                        child: Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 11, vertical: 7),
                              decoration: BoxDecoration(
                                color: kImperialRed.withValues(alpha: 0.1),
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Text(
                                item.word,
                                style: const TextStyle(
                                  fontSize: 21,
                                  fontWeight: FontWeight.bold,
                                  color: kImperialRed,
                                ),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    item.pinyin,
                                    style: const TextStyle(
                                      fontSize: 14.5,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    '${item.bn} (${item.en})',
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                      color: isDark
                                          ? Colors.white70
                                          : Colors.black87,
                                    ),
                                  ),
                                  if (item.formula.isNotEmpty) ...[
                                    const SizedBox(height: 3),
                                    Text(
                                      item.formula,
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w600,
                                        color: isDark
                                            ? Colors.amber.shade200
                                            : const Color(0xFF7A4F01),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                            IconButton(
                              tooltip: 'Listen',
                              visualDensity: VisualDensity.compact,
                              icon: const Icon(
                                Icons.volume_up_rounded,
                                color: kImperialRed,
                                size: 22,
                              ),
                              onPressed: () =>
                                  TtsService.instance.speak(item.word),
                            ),
                            IconButton(
                              tooltip: isFav
                                  ? 'Remove from Favorites'
                                  : 'Save to Favorites',
                              visualDensity: VisualDensity.compact,
                              icon: Icon(
                                isFav
                                    ? Icons.star_rounded
                                    : Icons.star_border_rounded,
                                color: isFav ? Colors.amber : Colors.grey,
                                size: 24,
                              ),
                              onPressed: () =>
                                  appState.toggleFavoriteWord(favKey),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              }),
            ],
          ),
        );
      },
    );
  }
}

// ============================================================================
// 7E. ACTIVE RECALL TYPING QUIZ (SEQUENTIAL + JUMP TO CARD + MULTI-SELECT)
// ============================================================================

class ActiveRecallQuizScreen extends StatefulWidget {
  final AppState appState;
  const ActiveRecallQuizScreen({super.key, required this.appState});

  @override
  State<ActiveRecallQuizScreen> createState() => _ActiveRecallQuizScreenState();
}

class _ActiveRecallQuizScreenState extends State<ActiveRecallQuizScreen> {
  final TextEditingController _answerController = TextEditingController();
  List<VocabWord> _pool = [];
  int _currentIndex = 0;
  int _correctCount = 0;
  int _attemptedCount = 0;
  bool _checked = false;
  bool _isCorrect = false;
  bool _showHint = false;
  bool _shuffleMode = false; // ডিফল্ট: ধারাবাহিক (Card 1 থেকে শুরু)

  static const List _sourceOptions = [
    {'id': 'hsk1', 'label': 'HSK 1'},
    {'id': 'hsk2', 'label': 'HSK 2'},
    {'id': 'hsk3', 'label': 'HSK 3'},
    {'id': 'hsk4', 'label': 'HSK 4 (A+B)'},
    {'id': 'hsk5', 'label': 'HSK 5 (A+B)'},
    {'id': 'hsk6', 'label': 'HSK 6 (A+B)'},
    {'id': 'department', 'label': 'Professions / Garments / Office'},
    {'id': 'daily_nature', 'label': 'Daily Life & Natural Words'},
    {'id': 'favorites', 'label': 'Starred / Favorite Words'},
  ];

  @override
  void initState() {
    super.initState();
    _rebuildPool();
  }

  @override
  void dispose() {
    _answerController.dispose();
    super.dispose();
  }

  void _rebuildPool() {
    final loaded = VocabRepository.instance.getQuizPool(
      selectedSources: widget.appState.quizSelectedSources,
      favoriteWordKeys: widget.appState.favoriteWordKeys,
    );
    if (_shuffleMode) {
      loaded.shuffle();
    }
    setState(() {
      _pool = loaded;
      _currentIndex = 0;
      _checked = false;
      _isCorrect = false;
      _showHint = false;
      _answerController.clear();
    });
  }

  String _activeSummaryLabel() {
    final s = widget.appState.quizSelectedSources;
    if (s.isEmpty) return 'HSK 1 + HSK 2';
    final labels = _sourceOptions.where((o) => s.contains(o['id'])).map((o) {
      final raw = o['label']!;
      if (raw.startsWith('HSK ')) {
        return raw.split('(').first.trim(); // "HSK 1", "HSK 2", "HSK 4"
      }
      return raw.split(' ').first;
    }).toList();
    if (labels.length <= 3) return labels.join(' + ');
    return '${labels.take(2).join(' + ')} +${labels.length - 2}';
  }

  void _openJumpToCardDialog() {
    if (_pool.isEmpty) return;
    final controller = TextEditingController();
    showDialog(
      context: context,
      builder: (ctx) {
        void submit() {
          final parsed = int.tryParse(controller.text.trim());
          if (parsed != null && parsed >= 1 && parsed <= _pool.length) {
            setState(() {
              _currentIndex = parsed - 1;
              _checked = false;
              _isCorrect = false;
              _showHint = false;
              _answerController.clear();
            });
            Navigator.pop(ctx);
          }
        }

        return AlertDialog(
          title: Text(
            'Jump to Card (1–${_pool.length})',
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
          ),
          content: TextField(
            controller: controller,
            autofocus: true,
            keyboardType: TextInputType.number,
            textInputAction: TextInputAction.go,
            onSubmitted: (_) => submit(),
            decoration: const InputDecoration(
              // কোনো উদাহরণ লেখা থাকবে না, একদম খালি থাকবে
              border: OutlineInputBorder(),
              isDense: true,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: kImperialRed),
              onPressed: submit,
              child: const Text('Go'),
            ),
          ],
        );
      },
    );
  }

  void _checkAnswer() {
    if (_pool.isEmpty || _checked) return;
    final word = _pool[_currentIndex];
    final input = _answerController.text.trim();
    if (input.isEmpty) return;

    final mode = widget.appState.quizMode;
    bool ok = false;
    if (mode == 'hanzi_to_pinyin') {
      ok = stripPinyinTones(input) == stripPinyinTones(word.pinyin);
    } else {
      ok = input.replaceAll(' ', '') == word.hanzi.replaceAll(' ', '');
    }

    setState(() {
      _checked = true;
      _isCorrect = ok;
      _attemptedCount++;
      if (ok) _correctCount++;
    });

    TtsService.instance.speak(word.hanzi);
  }

  void _nextWord() {
    if (_pool.isEmpty) return;
    setState(() {
      if (_currentIndex + 1 < _pool.length) {
        _currentIndex++;
      } else {
        if (_shuffleMode) {
          _pool.shuffle();
        }
        _currentIndex = 0;
      }
      _checked = false;
      _isCorrect = false;
      _showHint = false;
      _answerController.clear();
    });
  }

  void _openTopicSettingsSheet() {
    final tempSelected = Set<String>.from(widget.appState.quizSelectedSources);
    bool tempShuffle = _shuffleMode;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            return SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(18, 14, 18, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text(
                          'Quiz Topics & Level Filter',
                          style: TextStyle(
                              fontSize: 17, fontWeight: FontWeight.bold),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close_rounded),
                          onPressed: () => Navigator.pop(ctx),
                        ),
                      ],
                    ),
                    const Text(
                      'Select one or more levels/categories for your test:',
                      style: TextStyle(fontSize: 12.5, color: Colors.grey),
                    ),
                    const SizedBox(height: 10),
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: MediaQuery.of(ctx).size.height * 0.44,
                      ),
                      child: ListView(
                        shrinkWrap: true,
                        children: _sourceOptions.map((opt) {
                          final id = opt['id']!;
                          final label = opt['label']!;
                          final checked = tempSelected.contains(id);
                          return CheckboxListTile(
                            dense: true,
                            activeColor: kImperialRed,
                            title: Text(label,
                                style: const TextStyle(
                                    fontWeight: FontWeight.w600)),
                            value: checked,
                            onChanged: (val) {
                              setSheetState(() {
                                if (val == true) {
                                  tempSelected.add(id);
                                } else {
                                  tempSelected.remove(id);
                                }
                              });
                            },
                          );
                        }).toList(),
                      ),
                    ),
                    const Divider(height: 12),
                    SwitchListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      activeColor: kImperialRed,
                      title: const Text(
                        'Shuffle / Random Order',
                        style: TextStyle(fontWeight: FontWeight.w600),
                      ),
                      subtitle: Text(
                        tempShuffle
                            ? 'Words appear in random order'
                            : 'Words start sequentially from Card 1',
                        style: const TextStyle(fontSize: 11.5),
                      ),
                      value: tempShuffle,
                      onChanged: (val) {
                        setSheetState(() => tempShuffle = val);
                      },
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: kImperialRed,
                          padding: const EdgeInsets.symmetric(vertical: 13),
                        ),
                        icon: const Icon(Icons.check_rounded),
                        label: const Text(
                          'Apply & Start Quiz',
                          style: TextStyle(fontWeight: FontWeight.bold),
                        ),
                        onPressed: () async {
                          _shuffleMode = tempShuffle;
                          await widget.appState
                              .setQuizSelectedSources(tempSelected);
                          if (!ctx.mounted) return;
                          Navigator.pop(ctx);
                          _rebuildPool();
                        },
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = widget.appState.isDarkMode;
    final mode = widget.appState.quizMode;

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Active Recall Quiz', style: TextStyle(fontSize: 17)),
            Text(
              'Active: ${_activeSummaryLabel()} • ${_pool.length} words',
              style: const TextStyle(fontSize: 11.5, color: Colors.white70),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: 'Quiz Topics & Level Filter',
            icon: const Icon(Icons.settings_rounded),
            onPressed: _openTopicSettingsSheet,
          ),
        ],
      ),
      body: Column(
        children: [
          // Mode Switch Bar
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            color: isDark ? kNightCard : const Color(0xFFFFF5EE),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  _modeChip('hanzi_to_pinyin', 'Hanzi → Pinyin', mode),
                  const SizedBox(width: 8),
                  _modeChip('pinyin_to_hanzi', 'Pinyin → Hanzi', mode),
                  const SizedBox(width: 8),
                  _modeChip('bn_to_hanzi', 'বাংলা → Hanzi', mode),
                ],
              ),
            ),
          ),
          Expanded(
            child: _pool.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.filter_list_off_rounded,
                              size: 48, color: Colors.grey),
                          const SizedBox(height: 12),
                          const Text(
                            'No words found for selected topics.',
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 15),
                          ),
                          const SizedBox(height: 12),
                          FilledButton.icon(
                            style: FilledButton.styleFrom(
                                backgroundColor: kImperialRed),
                            onPressed: _openTopicSettingsSheet,
                            icon: const Icon(Icons.settings_rounded),
                            label: const Text('Select Topics'),
                          ),
                        ],
                      ),
                    ),
                  )
                : _buildQuizCard(isDark, mode),
          ),
        ],
      ),
    );
  }

  Widget _modeChip(String id, String label, String currentMode) {
    final selected = id == currentMode;
    return ChoiceChip(
      label: Text(
        label,
        style: TextStyle(
          fontSize: 12.5,
          fontWeight: FontWeight.bold,
          color: selected ? Colors.white : null,
        ),
      ),
      selected: selected,
      selectedColor: kImperialRed,
      onSelected: (_) async {
        await widget.appState.setQuizMode(id);
        setState(() {
          _checked = false;
          _isCorrect = false;
          _showHint = false;
          _answerController.clear();
        });
      },
    );
  }

  Widget _buildQuizCard(bool isDark, String mode) {
    final word = _pool[_currentIndex];
    final promptText = mode == 'hanzi_to_pinyin'
        ? word.hanzi
        : (mode == 'pinyin_to_hanzi' ? word.pinyin : word.bn);
    final answerText =
        mode == 'hanzi_to_pinyin' ? word.pinyin : word.hanzi;
    final inputHint = mode == 'hanzi_to_pinyin'
        ? 'Type pinyin (e.g. nihao)...'
        : 'Type Hanzi character...';

    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              // ট্যাপ করলে Jump to Card পপ-আপ উঠবে
              InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: _openJumpToCardDialog,
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        'Card ${_currentIndex + 1} / ${_pool.length}',
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          decoration: TextDecoration.underline,
                        ),
                      ),
                      const SizedBox(width: 4),
                      const Icon(
                        Icons.open_in_new_rounded,
                        size: 14,
                        color: kImperialRed,
                      ),
                    ],
                  ),
                ),
              ),
              Text(
                'Score: $_correctCount / $_attemptedCount',
                style: const TextStyle(
                  fontWeight: FontWeight.bold,
                  color: kImperialRed,
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 18),
            decoration: BoxDecoration(
              color: isDark ? kNightCard : const Color(0xFFFFFBF2),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: kImperialRed.withValues(alpha: 0.45),
                width: 1.5,
              ),
            ),
            child: Column(
              children: [
                Text(
                  promptText,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: mode == 'hanzi_to_pinyin' ? 40 : 26,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    IconButton.filledTonal(
                      icon: const Icon(Icons.volume_up_rounded),
                      onPressed: () => TtsService.instance.speak(word.hanzi),
                    ),
                    const SizedBox(width: 8),
                    TextButton.icon(
                      icon: const Icon(Icons.lightbulb_outline_rounded),
                      label: Text(_showHint ? 'Hide Hint' : 'Show Hint'),
                      onPressed: () =>
                          setState(() => _showHint = !_showHint),
                    ),
                  ],
                ),
                if (_showHint && !_checked)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      mode == 'bn_to_hanzi'
                          ? word.pinyin
                          : '${word.bn}${word.en.isNotEmpty ? " • ${word.en}" : ""}',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 13.5,
                        color: isDark ? Colors.white70 : Colors.black54,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 18),
          TextField(
            controller: _answerController,
            enabled: !_checked,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _checkAnswer(),
            decoration: InputDecoration(
              hintText: inputHint,
              filled: true,
              fillColor: isDark ? kNightCard : Colors.white,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
              ),
            ),
          ),
          const SizedBox(height: 14),
          if (!_checked)
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: kImperialRed,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
                onPressed: _checkAnswer,
                child: const Text(
                  'Check Answer',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                ),
              ),
            )
          else ...[
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: _isCorrect
                    ? Colors.green.withValues(alpha: 0.14)
                    : Colors.red.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: _isCorrect ? Colors.green : Colors.red,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _isCorrect ? '✓ Correct!' : '✗ Not quite right',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.bold,
                      color: _isCorrect ? Colors.green.shade700 : Colors.red,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text('Answer: $answerText (${word.hanzi} • ${word.pinyin})',
                      style: const TextStyle(
                          fontWeight: FontWeight.bold, fontSize: 15)),
                  const SizedBox(height: 2),
                  Text('${word.bn}${word.en.isNotEmpty ? " • ${word.en}" : ""}'),
                ],
              ),
            ),
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: kImperialRed,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
                icon: const Icon(Icons.arrow_forward_rounded),
                label: const Text(
                  'Next Word',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                ),
                onPressed: _nextWord,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

// ============================================================================
// 8. PART A & PART B SELECTION SCREEN (FOR HSK 4, 5, 6)
// ============================================================================

class PartSelectionScreen extends StatelessWidget {
  final HskLevelCard level;
  final AppState appState;

  const PartSelectionScreen({
    super.key,
    required this.level,
    required this.appState,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = appState.isDarkMode;
    return Scaffold(
      appBar: AppBar(title: Text(level.title)),
      body: ListView.separated(
        padding: const EdgeInsets.all(16),
        itemCount: level.courses.length,
        separatorBuilder: (_, __) => const SizedBox(height: 12),
        itemBuilder: (context, index) {
          final course = level.courses[index];
          return InkWell(
            borderRadius: BorderRadius.circular(16),
            onTap: () {
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => CourseDetailScreen(
                    course: course,
                    appState: appState,
                  ),
                ),
              );
            },
            child: Container(
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(
                color: isDark ? kNightCard : const Color(0xFFFFF7F7),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: isDark ? Colors.white12 : const Color(0xFFEEDDDD),
                ),
              ),
              child: Row(
                children: [
                  CircleAvatar(
                    radius: 22,
                    backgroundColor: kImperialRed,
                    foregroundColor: Colors.white,
                    child: Text(
                      course.partLabel,
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 16,
                      ),
                    ),
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          course.title,
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          course.subtitle,
                          style: TextStyle(
                            fontSize: 13,
                            color: isDark ? Colors.white60 : Colors.black54,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Icon(Icons.chevron_right_rounded),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

// ============================================================================
// 9. VOCABULARY LIST SCREEN
// ============================================================================

class VocabListScreen extends StatefulWidget {
  final VocabGroup group;
  final AppState appState;
  final String initialTag;

  const VocabListScreen({
    super.key,
    required this.group,
    required this.appState,
    this.initialTag = 'All',
  });

  @override
  State<VocabListScreen> createState() => _VocabListScreenState();
}

class _VocabListScreenState extends State<VocabListScreen> {
  late String _selectedTag;
  String _localQuery = '';

  @override
  void initState() {
    super.initState();
    _selectedTag = widget.group.tags.contains(widget.initialTag)
        ? widget.initialTag
        : 'All';
  }

  List<VocabWord> get _filteredWords {
    Iterable<VocabWord> list = widget.group.words;
    if (_selectedTag != 'All') {
      list = list.where((w) => w.tag == _selectedTag);
    }
    if (_localQuery.trim().isNotEmpty) {
      return VocabRepository.instance.search(_localQuery, pool: list.toList());
    }
    return list.toList();
  }

  @override
  Widget build(BuildContext context) {
    final words = _filteredWords;
    final tags = widget.group.tags;

    return AnimatedBuilder(
      animation: widget.appState,
      builder: (context, _) {
        final isPinned =
            widget.appState.isSlicePinned(widget.group.id, _selectedTag);
        final pinLabel = _selectedTag == 'All'
            ? widget.group.title
            : '${widget.group.title} • $_selectedTag';

        return Scaffold(
          appBar: AppBar(
            title: Text(
              _selectedTag == 'All'
                  ? widget.group.title
                  : '${widget.group.title} ($_selectedTag)',
            ),
            actions: [
              IconButton(
                tooltip: 'Pin "$pinLabel" to Favorites',
                icon: Icon(
                  isPinned ? Icons.star_rounded : Icons.star_border_rounded,
                  color: isPinned ? Colors.amber : Colors.white,
                ),
                onPressed: () {
                  widget.appState
                      .toggleFavoriteSlice(widget.group.id, _selectedTag);
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      duration: const Duration(seconds: 1),
                      content: Text(
                        isPinned
                            ? 'Removed "$pinLabel" from Favorites'
                            : 'Pinned "$pinLabel" to Favorites',
                      ),
                    ),
                  );
                },
              ),
              if (words.isNotEmpty)
                TextButton.icon(
                  onPressed: () {
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => FlashcardPracticeScreen(
                          title: pinLabel,
                          words: words,
                        ),
                      ),
                    );
                  },
                  icon: const Icon(Icons.style_rounded, color: Colors.white),
                  label: const Text(
                    'Practice',
                    style: TextStyle(color: Colors.white),
                  ),
                ),
            ],
          ),
          body: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
                child: TextField(
                  onChanged: (v) => setState(() => _localQuery = v),
                  decoration: InputDecoration(
                    hintText: 'Filter in this list (English / Pinyin / Hanzi)...',
                    prefixIcon: const Icon(Icons.search_rounded),
                    isDense: true,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                ),
              ),
              if (tags.length > 2)
                SizedBox(
                  height: 44,
                  child: ListView.separated(
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    scrollDirection: Axis.horizontal,
                    itemCount: tags.length,
                    separatorBuilder: (_, __) => const SizedBox(width: 8),
                    itemBuilder: (_, i) {
                      final t = tags[i];
                      final selected = t == _selectedTag;
                      return ChoiceChip(
                        label: Text(t),
                        selected: selected,
                        onSelected: (_) => setState(() => _selectedTag = t),
                      );
                    },
                  ),
                ),
              Expanded(
                child: words.isEmpty
                    ? const Center(
                        child: Text('No words found in this category.'))
                    : ListView.builder(
                        padding: const EdgeInsets.all(14),
                        itemCount: words.length,
                        itemBuilder: (_, index) => VocabCardWidget(
                          word: words[index],
                          appState: widget.appState,
                        ),
                      ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class VocabCardWidget extends StatelessWidget {
  final VocabWord word;
  final AppState appState;
  final bool showSourceBadge;
  final bool showWriteButton;

  const VocabCardWidget({
    super.key,
    required this.word,
    required this.appState,
    this.showSourceBadge = false,
    this.showWriteButton = false,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = appState.isDarkMode;
    final isSaved = appState.favoriteWordKeys.contains(word.uniqueKey);
    final posType = word.posType;
    final hanziColor = PosColorHelper.getHanziColor(
      posType,
      isDark: isDark,
      enableHighlight: word.isHsk1To3,
    );
    final posLabel =
        word.isHsk1To3 ? PosColorHelper.getPosBadgeLabel(posType) : '';

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: isDark ? kNightCard : Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: isDark ? Colors.white12 : const Color(0xFFE8DFD3),
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () => TtsService.instance.speak(word.hanzi),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (showSourceBadge)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Text(
                          '${word.groupTitle} • ${word.tag}',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: isDark ? Colors.white54 : Colors.black45,
                          ),
                        ),
                      ),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Flexible(
                          child: Text(
                            word.hanzi,
                            style: TextStyle(
                              fontSize: 24,
                              fontWeight: FontWeight.bold,
                              color: hanziColor,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Icon(
                          Icons.volume_up_rounded,
                          size: 18,
                          color: kImperialRed.withValues(alpha: 0.75),
                        ),
                        if (posLabel.isNotEmpty) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 7, vertical: 2),
                            decoration: BoxDecoration(
                              color: hanziColor.withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              posLabel,
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.bold,
                                color: hanziColor,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      word.pinyin,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: isDark ? const Color(0xFFEF5350) : kImperialRed,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      word.en,
                      style: TextStyle(
                        fontSize: 13.5,
                        color: isDark ? Colors.white70 : Colors.black87,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      word.pron.isNotEmpty
                          ? '${word.bn} (${word.pron})'
                          : word.bn,
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                        color: isDark ? Colors.white : Colors.black,
                      ),
                    ),
                  ],
                ),
              ),
              Column(
                children: [
                  IconButton(
                    tooltip: 'Save Word',
                    icon: Icon(
                      isSaved ? Icons.star_rounded : Icons.star_border_rounded,
                      color: isSaved ? Colors.amber : Colors.grey,
                    ),
                    onPressed: () =>
                        appState.toggleFavoriteWord(word.uniqueKey),
                  ),
                  if (showWriteButton)
                    IconButton(
                      tooltip: 'Write Hanzi Full-Screen',
                      icon:
                          const Icon(Icons.brush_rounded, color: kImperialRed),
                      onPressed: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => FullScreenFavoriteWritingScreen(
                              word: word,
                              isDark: isDark,
                            ),
                          ),
                        );
                      },
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ============================================================================
// 10A. FLASHCARD PRACTICE + CLEAN DIAGONAL HANZI WRITING PAD (米字格)
// ============================================================================

class FlashcardPracticeScreen extends StatefulWidget {
  final String title;
  final List<VocabWord> words;

  const FlashcardPracticeScreen({
    super.key,
    required this.title,
    required this.words,
  });

  @override
  State<FlashcardPracticeScreen> createState() =>
      _FlashcardPracticeScreenState();
}

class _FlashcardPracticeScreenState extends State<FlashcardPracticeScreen>
    with SingleTickerProviderStateMixin {
  late List<VocabWord> _queue;
  int _masteredCount = 0;
  bool _isWritingMode = false;
  bool _isFlipped = false;

  final List<List<Offset>> _strokes = [];
  List<Offset> _currentStroke = [];

  late AnimationController _flipCtrl;
  late Animation<double> _flipAnim;

  @override
  void initState() {
    super.initState();
    _queue = List<VocabWord>.from(widget.words)..shuffle();
    _flipCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 350),
    );
    _flipAnim = Tween<double>(begin: 0, end: math.pi).animate(
      CurvedAnimation(parent: _flipCtrl, curve: Curves.easeInOut),
    );
  }

  @override
  void dispose() {
    _flipCtrl.dispose();
    super.dispose();
  }

  void _toggleFlip() {
    if (_isFlipped) {
      _flipCtrl.reverse();
    } else {
      _flipCtrl.forward();
    }
    setState(() => _isFlipped = !_isFlipped);
  }

  void _nextCard({required bool gotIt}) {
    final current = _queue.removeAt(0);
    if (gotIt) {
      _masteredCount++;
    } else {
      _queue.add(current);
    }
    _flipCtrl.reset();
    setState(() {
      _isFlipped = false;
      _strokes.clear();
      _currentStroke = [];
    });
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    if (_queue.isEmpty) {
      return Scaffold(
        appBar: AppBar(title: Text('Practice • ${widget.title}')),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.emoji_events_rounded,
                    size: 72, color: Colors.amber),
                const SizedBox(height: 14),
                const Text(
                  'Session Complete!',
                  style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 8),
                Text('You reviewed all $_masteredCount words.'),
                const SizedBox(height: 20),
                ElevatedButton(
                  onPressed: () {
                    setState(() {
                      _queue = List<VocabWord>.from(widget.words)..shuffle();
                      _masteredCount = 0;
                    });
                  },
                  child: const Text('Practice Again'),
                ),
              ],
            ),
          ),
        ),
      );
    }

    final word = _queue.first;

    return Scaffold(
      appBar: AppBar(
        title: Text('Practice ($_masteredCount/${widget.words.length})'),
      ),
      body: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
        child: Column(
          children: [
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment(
                  value: false,
                  icon: Icon(Icons.visibility_rounded),
                  label: Text('Reading Mode'),
                ),
                ButtonSegment(
                  value: true,
                  icon: Icon(Icons.draw_rounded),
                  label: Text('Hanzi Writing'),
                ),
              ],
              selected: {_isWritingMode},
              onSelectionChanged: (s) {
                _flipCtrl.reset();
                setState(() {
                  _isWritingMode = s.first;
                  _isFlipped = false;
                  _strokes.clear();
                });
              },
            ),
            SizedBox(height: _isWritingMode ? 10 : 18),
            if (_isWritingMode)
              GestureDetector(
                onTap: _toggleFlip,
                child: AnimatedBuilder(
                  animation: _flipAnim,
                  builder: (context, _) {
                    final angle = _flipAnim.value;
                    final showBack = angle > math.pi / 2;
                    return Transform(
                      alignment: Alignment.center,
                      transform: Matrix4.identity()
                        ..setEntry(3, 2, 0.001)
                        ..rotateY(angle),
                      child: Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 10),
                        decoration: BoxDecoration(
                          color: isDark ? kNightCard : Colors.white,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: kImperialRed.withValues(alpha: 0.35),
                            width: 1.4,
                          ),
                        ),
                        child: showBack
                            ? Transform(
                                alignment: Alignment.center,
                                transform: Matrix4.identity()..rotateY(math.pi),
                                child: _buildCompactCardBack(word, isDark),
                              )
                            : _buildCompactCardFront(word),
                      ),
                    );
                  },
                ),
              )
            else
              Expanded(
                child: GestureDetector(
                  onTap: _toggleFlip,
                  child: AnimatedBuilder(
                    animation: _flipAnim,
                    builder: (context, _) {
                      final angle = _flipAnim.value;
                      final showBack = angle > math.pi / 2;
                      return Transform(
                        alignment: Alignment.center,
                        transform: Matrix4.identity()
                          ..setEntry(3, 2, 0.001)
                          ..rotateY(angle),
                        child: Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(24),
                          decoration: BoxDecoration(
                            color: isDark ? kNightCard : Colors.white,
                            borderRadius: BorderRadius.circular(18),
                            border: Border.all(
                              color: kImperialRed.withValues(alpha: 0.35),
                              width: 1.5,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.08),
                                blurRadius: 12,
                                offset: const Offset(0, 4),
                              ),
                            ],
                          ),
                          child: showBack
                              ? Transform(
                                  alignment: Alignment.center,
                                  transform: Matrix4.identity()
                                    ..rotateY(math.pi),
                                  child: _buildCardBack(word, isDark),
                                )
                              : _buildCardFront(word),
                        ),
                      );
                    },
                  ),
                ),
              ),
            if (_isWritingMode) ...[
              const SizedBox(height: 6),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    'Draw Hanzi below:',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                  ),
                  Row(
                    children: [
                      TextButton.icon(
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed: _strokes.isEmpty
                            ? null
                            : () => setState(() => _strokes.removeLast()),
                        icon: const Icon(Icons.undo_rounded, size: 18),
                        label: const Text('Undo'),
                      ),
                      TextButton.icon(
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed: _strokes.isEmpty
                            ? null
                            : () => setState(() => _strokes.clear()),
                        icon: const Icon(Icons.delete_outline_rounded, size: 18),
                        label: const Text('Clear'),
                      ),
                    ],
                  ),
                ],
              ),
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(16),
                  child: Container(
                    width: double.infinity,
                    decoration: BoxDecoration(
                      color: isDark ? const Color(0xFF1A1A1A) : Colors.white,
                      border: Border.all(color: kImperialRed, width: 1.6),
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: GestureDetector(
                      onPanStart: (details) {
                        setState(() {
                          _currentStroke = [details.localPosition];
                          _strokes.add(_currentStroke);
                        });
                      },
                      onPanUpdate: (details) {
                        setState(() {
                          _currentStroke.add(details.localPosition);
                        });
                      },
                      onPanEnd: (_) => _currentStroke = [],
                      child: CustomPaint(
                        painter: _HanziPadPainter(
                          strokes: _strokes,
                          strokeColor: isDark ? Colors.white : Colors.black87,
                          showDiagonalGuides: true,
                        ),
                        size: Size.infinite,
                      ),
                    ),
                  ),
                ),
              ),
            ],
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 13),
                    ),
                    onPressed: () => _nextCard(gotIt: false),
                    icon: const Icon(Icons.refresh_rounded),
                    label: const Text('Study Again'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: kImperialRed,
                      padding: const EdgeInsets.symmetric(vertical: 13),
                    ),
                    onPressed: () => _nextCard(gotIt: true),
                    icon: const Icon(Icons.check_circle_rounded),
                    label: const Text('Got It'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCompactCardFront(VocabWord w) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          w.bn,
          textAlign: TextAlign.center,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 2),
        Text(
          '${w.en} • Tap card to reveal Hanzi',
          textAlign: TextAlign.center,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 12.5, color: Colors.grey),
        ),
      ],
    );
  }

  Widget _buildCompactCardBack(VocabWord w, bool isDark) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Text(
          w.hanzi,
          style: const TextStyle(fontSize: 28, fontWeight: FontWeight.bold),
        ),
        const SizedBox(width: 12),
        Flexible(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                w.pinyin,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.bold,
                  color: isDark ? const Color(0xFFEF5350) : kImperialRed,
                ),
              ),
              Text(
                w.bn,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style:
                    const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
              ),
            ],
          ),
        ),
        IconButton(
          icon: const Icon(Icons.volume_up_rounded, color: kImperialRed),
          onPressed: () => TtsService.instance.speak(w.hanzi),
        ),
      ],
    );
  }

  Widget _buildCardFront(VocabWord w) {
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Text(
          w.hanzi,
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 48, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        IconButton(
          icon: const Icon(Icons.volume_up_rounded,
              color: kImperialRed, size: 30),
          onPressed: () => TtsService.instance.speak(w.hanzi),
        ),
        const SizedBox(height: 10),
        const Text(
          'Tap card to reveal meaning',
          style: TextStyle(fontSize: 12, color: Colors.grey),
        ),
      ],
    );
  }

  Widget _buildCardBack(VocabWord w, bool isDark) {
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Text(
          w.hanzi,
          style: const TextStyle(fontSize: 38, fontWeight: FontWeight.bold),
        ),
        IconButton(
          icon: const Icon(Icons.volume_up_rounded, color: kImperialRed),
          onPressed: () => TtsService.instance.speak(w.hanzi),
        ),
        const SizedBox(height: 4),
        Text(
          w.pinyin,
          style: TextStyle(
            fontSize: 20,
            fontWeight: FontWeight.bold,
            color: isDark ? const Color(0xFFEF5350) : kImperialRed,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          w.pron.isNotEmpty ? '${w.bn} (${w.pron})' : w.bn,
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 4),
        Text(
          w.en,
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 14, color: Colors.grey),
        ),
      ],
    );
  }
}

// ============================================================================
// 10B. FAVORITES FULL-SCREEN HANZI WRITING (WITH STROKE ANIMATION & GUIDES)
// ============================================================================

class FullScreenFavoriteWritingScreen extends StatefulWidget {
  final VocabWord word;
  final bool isDark;
  final AppState? appState; // অপশনাল: Settings-এর অ্যানিমেশন স্পিড পড়ার জন্য

  const FullScreenFavoriteWritingScreen({
    super.key,
    required this.word,
    required this.isDark,
    this.appState,
  });

  @override
  State<FullScreenFavoriteWritingScreen> createState() =>
      _FullScreenFavoriteWritingScreenState();
}

class _FullScreenFavoriteWritingScreenState
    extends State<FullScreenFavoriteWritingScreen>
    with TickerProviderStateMixin {
  int _charIdx = 0;
  final List<List<Offset>> _strokes = [];
  List<Offset> _currentStroke = [];

  double _brushWidth = 13.0;
  bool _colorByStrokeOrder = true;
  bool _isSelfTestMode = false;
  bool _showColoredCheckChar = false;

  late AnimationController _flipController;
  late Animation<double> _flipAnimation;
  late AnimationController _strokeAnimController;
  bool _isAnimatingStrokes = false;

  List<String> get _chars {
    final chars = widget.word.hanzi.runes
        .map((r) => String.fromCharCode(r).trim())
        .where((c) => c.isNotEmpty)
        .toList();
    return chars.isEmpty ? ['一'] : chars;
  }

  String get _targetChar => _chars[_charIdx.clamp(0, _chars.length - 1)];

  List<dynamic>? get _currentMedians {
    final data = VocabRepository.instance.getStrokeData(_targetChar);
    if (data == null) return null;
    final m = data['medians'];
    if (m is List<dynamic> && m.isNotEmpty) return m;
    return null;
  }

  @override
  void initState() {
    super.initState();
    _flipController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 380),
    );
    _flipAnimation = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(parent: _flipController, curve: Curves.easeInOut),
    );
    _strokeAnimController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2000),
    );
  }

  @override
  void dispose() {
    _flipController.dispose();
    _strokeAnimController.dispose();
    super.dispose();
  }

  void _stopStrokeAnimation() {
    if (_isAnimatingStrokes || _strokeAnimController.isAnimating) {
      _strokeAnimController.stop();
      _strokeAnimController.reset();
      _isAnimatingStrokes = false;
    }
  }

  void _toggleStrokeAnimation() {
    final medians = _currentMedians;
    if (medians == null || medians.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content:
              Text('“$_targetChar” অক্ষরের অফলাইন স্ট্রোক ডেটা পাওয়া যায়নি।'),
          duration: const Duration(seconds: 2),
        ),
      );
      return;
    }

    HapticFeedback.selectionClick();
    if (_isAnimatingStrokes) {
      setState(() => _stopStrokeAnimation());
      return;
    }

    final secPerStroke = widget.appState?.strokeAnimSeconds ?? 2;
    final totalMs = (medians.length * secPerStroke * 1000).clamp(1000, 60000);
    _strokeAnimController.duration = Duration(milliseconds: totalMs);
    setState(() {
      _isSelfTestMode = false;
      _showColoredCheckChar = false;
      _isAnimatingStrokes = true;
    });
    _strokeAnimController.forward(from: 0.0);
  }

  void _toggleFlipSelfTest() {
    HapticFeedback.selectionClick();
    _stopStrokeAnimation();
    final nextMode = !_isSelfTestMode;
    if (nextMode) {
      _flipController.forward();
    } else {
      _flipController.reverse();
    }
    setState(() {
      _isSelfTestMode = nextMode;
      _strokes.clear();
      _currentStroke = [];
      _showColoredCheckChar = false;
    });
  }

  void _switchChar(int newIdx) {
    _flipController.reset();
    _stopStrokeAnimation();
    setState(() {
      _charIdx = newIdx;
      _strokes.clear();
      _currentStroke = [];
      _isSelfTestMode = false;
      _showColoredCheckChar = false;
    });
  }

  Widget _buildBrushChip(String label, double width, bool isDark) {
    final selected = _brushWidth == width;
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: () => setState(() => _brushWidth = width),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        decoration: BoxDecoration(
          color: selected
              ? kImperialRed
              : (isDark ? kNightCard : Colors.grey.shade200),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.bold,
            color: selected
                ? Colors.white
                : (isDark ? Colors.white70 : Colors.black87),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = widget.isDark;
    final currentMedians = _currentMedians;
    final totalStrokes = currentMedians?.length ?? 0;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Favorite Hanzi Writing'),
      ),
      body: Column(
        children: [
          Container(
            width: double.infinity,
            margin: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            padding: const EdgeInsets.all(11),
            decoration: BoxDecoration(
              color: isDark ? kNightCard : kWarmCream,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: isDark ? Colors.white12 : const Color(0xFFE5DCCB),
              ),
            ),
            child: Row(
              children: [
                InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: () => TtsService.instance.speak(_targetChar),
                  child: Container(
                    width: 50,
                    height: 50,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: kImperialRed.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: kImperialRed.withValues(alpha: 0.35),
                      ),
                    ),
                    child: Text(
                      _targetChar,
                      style: const TextStyle(
                        fontSize: 28,
                        fontWeight: FontWeight.bold,
                        color: kImperialRed,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${widget.word.pinyin} • ${widget.word.bn}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        totalStrokes > 0
                            ? 'মোট স্ট্রোক: $totalStrokesটি • আপনার টান: ${_strokes.length}'
                            : '${widget.word.en} • আপনার টান: ${_strokes.length}',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: isDark ? Colors.white70 : Colors.black87,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: 'Listen Pronunciation',
                  icon: const Icon(Icons.volume_up_rounded,
                      color: kImperialRed),
                  onPressed: () => TtsService.instance.speak(_targetChar),
                ),
                if (_chars.length > 1)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.chevron_left_rounded),
                        onPressed:
                            _charIdx > 0 ? () => _switchChar(_charIdx - 1) : null,
                      ),
                      Text('${_charIdx + 1}/${_chars.length}',
                          style: const TextStyle(fontWeight: FontWeight.bold)),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.chevron_right_rounded),
                        onPressed: _charIdx < _chars.length - 1
                            ? () => _switchChar(_charIdx + 1)
                            : null,
                      ),
                    ],
                  ),
              ],
            ),
          ),
          // Brush, Animation & Color bar
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
            child: Row(
              children: [
                Text(
                  'কলম:',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: isDark ? Colors.white70 : Colors.black87,
                  ),
                ),
                const SizedBox(width: 5),
                _buildBrushChip('চিকন', 7.0, isDark),
                const SizedBox(width: 4),
                _buildBrushChip('মাঝারি', 13.0, isDark),
                const SizedBox(width: 4),
                _buildBrushChip('মোটা', 20.0, isDark),
                const Spacer(),
                if (currentMedians != null) ...[
                  InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: _toggleStrokeAnimation,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(
                        color: _isAnimatingStrokes
                            ? kImperialRed
                            : kImperialRed.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: kImperialRed),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            _isAnimatingStrokes
                                ? Icons.stop_rounded
                                : Icons.play_arrow_rounded,
                            size: 15,
                            color: _isAnimatingStrokes
                                ? Colors.white
                                : kImperialRed,
                          ),
                          const SizedBox(width: 3),
                          Text(
                            _isAnimatingStrokes ? 'থামান' : 'অ্যানিমেশন',
                            style: TextStyle(
                              fontSize: 11.2,
                              fontWeight: FontWeight.bold,
                              color: _isAnimatingStrokes
                                  ? Colors.white
                                  : kImperialRed,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => setState(
                      () => _colorByStrokeOrder = !_colorByStrokeOrder),
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: _colorByStrokeOrder
                          ? kImperialRed.withValues(alpha: 0.14)
                          : (isDark ? kNightCard : Colors.grey.shade200),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.palette_rounded,
                          size: 14,
                          color: _colorByStrokeOrder
                              ? kImperialRed
                              : (isDark ? Colors.white60 : Colors.black54),
                        ),
                        const SizedBox(width: 3),
                        Text(
                          _colorByStrokeOrder ? 'রঙিন' : 'কালো',
                          style: TextStyle(
                            fontSize: 11.2,
                            fontWeight: FontWeight.bold,
                            color: _colorByStrokeOrder
                                ? kImperialRed
                                : (isDark ? Colors.white60 : Colors.black54),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: Center(
              child: AnimatedBuilder(
                animation: _flipAnimation,
                builder: (context, child) {
                  final angle = _flipAnimation.value * math.pi;
                  final isBack = angle > math.pi / 2;
                  return Transform(
                    alignment: Alignment.center,
                    transform: Matrix4.identity()
                      ..setEntry(3, 2, 0.001)
                      ..rotateY(angle),
                    child: Transform(
                      alignment: Alignment.center,
                      transform: Matrix4.identity()
                        ..rotateY(isBack ? math.pi : 0.0),
                      child: child,
                    ),
                  );
                },
                child: AspectRatio(
                  aspectRatio: 1.0,
                  child: Container(
                    margin:
                        const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                    decoration: BoxDecoration(
                      color: isDark ? const Color(0xFF191919) : Colors.white,
                      border: Border.all(
                        color: _isSelfTestMode
                            ? const Color(0xFF2E7D32)
                            : kImperialRed,
                        width: 2.2,
                      ),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: GestureDetector(
                        onPanStart: (details) {
                          if (_isAnimatingStrokes) _stopStrokeAnimation();
                          setState(() {
                            _currentStroke = [details.localPosition];
                            _strokes.add(_currentStroke);
                          });
                        },
                        onPanUpdate: (details) {
                          setState(() {
                            _currentStroke.add(details.localPosition);
                          });
                        },
                        onPanEnd: (_) => _currentStroke = [],
                        child: LayoutBuilder(
                          builder: (context, constraints) {
                            final boxSize = math.min(
                                constraints.maxWidth, constraints.maxHeight);
                            return Stack(
                              alignment: Alignment.center,
                              children: [
                                if (!_isSelfTestMode && !_showColoredCheckChar)
                                  IgnorePointer(
                                    child: Text(
                                      _targetChar,
                                      style: TextStyle(
                                        fontSize: boxSize * 0.72,
                                        height: 1.0,
                                        fontWeight: FontWeight.w500,
                                        color: isDark
                                            ? Colors.white
                                                .withValues(alpha: 0.14)
                                            : Colors.black
                                                .withValues(alpha: 0.13),
                                      ),
                                    ),
                                  ),
                                if (_showColoredCheckChar)
                                  IgnorePointer(
                                    child: Text(
                                      _targetChar,
                                      style: TextStyle(
                                        fontSize: boxSize * 0.72,
                                        height: 1.0,
                                        fontWeight: FontWeight.bold,
                                        color: kImperialRed.withValues(
                                            alpha: isDark ? 0.55 : 0.42),
                                      ),
                                    ),
                                  ),
                                AnimatedBuilder(
                                  animation: _strokeAnimController,
                                  builder: (_, __) => CustomPaint(
                                    painter: _HanziPadPainter(
                                      strokes: _strokes,
                                      strokeColor: isDark
                                          ? Colors.white
                                          : Colors.black87,
                                      strokeWidth: _brushWidth,
                                      colorByStrokeOrder: _colorByStrokeOrder,
                                      showDiagonalGuides: true,
                                      guideMedians: _isAnimatingStrokes
                                          ? currentMedians
                                          : null,
                                      guideProgress:
                                          _strokeAnimController.value,
                                    ),
                                    size: Size.infinite,
                                  ),
                                ),
                              ],
                            );
                          },
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 4, 10, 14),
            child: Row(
              children: [
                IconButton(
                  tooltip: 'Undo',
                  icon: const Icon(Icons.undo_rounded),
                  onPressed: _strokes.isEmpty
                      ? null
                      : () => setState(() => _strokes.removeLast()),
                ),
                IconButton(
                  tooltip: 'Clear',
                  icon: const Icon(Icons.delete_outline_rounded),
                  onPressed: (_strokes.isEmpty &&
                          !_showColoredCheckChar &&
                          !_isAnimatingStrokes)
                      ? null
                      : () => setState(() {
                            _strokes.clear();
                            _currentStroke = [];
                            _showColoredCheckChar = false;
                            _stopStrokeAnimation();
                          }),
                ),
                const SizedBox(width: 4),
                Expanded(
                  flex: 3,
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: _isSelfTestMode
                          ? kImperialRed
                          : const Color(0xFF2E7D32),
                      side: BorderSide(
                        color: _isSelfTestMode
                            ? kImperialRed
                            : const Color(0xFF2E7D32),
                      ),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 11),
                    ),
                    onPressed: _toggleFlipSelfTest,
                    icon: const Icon(Icons.flip_rounded, size: 18),
                    label: Text(
                      _isSelfTestMode ? 'দেখে লিখুন' : 'নিজে লিখুন',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(
                  flex: 2,
                  child: FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: _showColoredCheckChar
                          ? const Color(0xFF2E7D32)
                          : kImperialRed,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 11),
                    ),
                    onPressed: () {
                      HapticFeedback.lightImpact();
                      setState(() =>
                          _showColoredCheckChar = !_showColoredCheckChar);
                    },
                    icon: const Icon(Icons.visibility_rounded, size: 17),
                    label: const Text('Check',
                        style: TextStyle(fontSize: 12.5)),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ============================================================================
// 10C. HANZI WRITING COURSE SCREEN (HSK 1-2, HSK 3, HSK 4, HSK 5 & HSK 6)
// ============================================================================

const List<Color> kHanziStrokeColors = [
  Color(0xFFC62828), // 1. Red
  Color(0xFF1565C0), // 2. Blue
  Color(0xFF2E7D32), // 3. Green
  Color(0xFFEF6C00), // 4. Orange
  Color(0xFF6A1B9A), // 5. Purple
  Color(0xFF00695C), // 6. Teal
  Color(0xFFAD1457), // 7. Pink
  Color(0xFF4E342E), // 8. Brown
  Color(0xFF283593), // 9. Indigo
  Color(0xFF558B2F), // 10. Light Green
];

class HanziWritingCourseScreen extends StatefulWidget {
  final AppState appState;
  const HanziWritingCourseScreen({super.key, required this.appState});

  @override
  State<HanziWritingCourseScreen> createState() =>
      _HanziWritingCourseScreenState();
}

class _HanziWritingCourseScreenState extends State<HanziWritingCourseScreen>
    with TickerProviderStateMixin {
  String _selectedLevelKey = 'hsk12'; // 'hsk12', 'hsk3', 'hsk4', 'hsk5', 'hsk6'
  int _chapterIdx = 0;
  int _charIdx = 0;
  int _activeStep = 0;
  final List<List<Offset>> _strokes = [];
  List<Offset> _currentStroke = [];

  double _brushWidth = 13.0;
  bool _colorByStrokeOrder = true;
  bool _isSelfTestMode = false;
  bool _showColoredCheckChar = false;

  late AnimationController _flipController;
  late Animation<double> _flipAnimation;
  late AnimationController _strokeAnimController;
  bool _isAnimatingStrokes = false;
  int? _highlightStrokeIdx;

  List<HanziCourseChapter> get _chapters {
    final repo = VocabRepository.instance;
    if (_selectedLevelKey == 'hsk3' && repo.hanziHsk3Chapters.isNotEmpty) {
      return repo.hanziHsk3Chapters;
    }
    if (_selectedLevelKey == 'hsk4' && repo.hanziHsk4Chapters.isNotEmpty) {
      return repo.hanziHsk4Chapters;
    }
    if (_selectedLevelKey == 'hsk5' && repo.hanziHsk5Chapters.isNotEmpty) {
      return repo.hanziHsk5Chapters;
    }
    if (_selectedLevelKey == 'hsk6' && repo.hanziHsk6Chapters.isNotEmpty) {
      return repo.hanziHsk6Chapters;
    }
    return repo.hanziChapters;
  }

  HanziCourseChapter get _chapter =>
      _chapters[_chapterIdx.clamp(0, _chapters.length - 1)];

  HanziCourseChar get _char =>
      _chapter.characters[_charIdx.clamp(0, _chapter.characters.length - 1)];

  List<dynamic>? get _currentMedians {
    final data = VocabRepository.instance.getStrokeData(_char.char);
    if (data == null) return null;
    final m = data['medians'];
    if (m is List<dynamic> && m.isNotEmpty) return m;
    return null;
  }

  Color _colorForStep(int idx) =>
      kHanziStrokeColors[idx % kHanziStrokeColors.length];

  @override
  void initState() {
    super.initState();
    _flipController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 380),
    );
    _flipAnimation = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(parent: _flipController, curve: Curves.easeInOut),
    );
    _strokeAnimController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2000),
    );
  }

  @override
  void dispose() {
    _flipController.dispose();
    _strokeAnimController.dispose();
    super.dispose();
  }

  void _stopStrokeAnimation() {
    if (_isAnimatingStrokes ||
        _highlightStrokeIdx != null ||
        _strokeAnimController.isAnimating) {
      _strokeAnimController.stop();
      _strokeAnimController.reset();
      _isAnimatingStrokes = false;
      _highlightStrokeIdx = null;
    }
  }

  void _toggleStrokeAnimation() {
    final medians = _currentMedians;
    if (medians == null || medians.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content:
              Text('“${_char.char}” অক্ষরের অফলাইন স্ট্রোক ডেটা পাওয়া যায়নি।'),
          duration: const Duration(seconds: 2),
        ),
      );
      return;
    }

    HapticFeedback.selectionClick();
    if (_isAnimatingStrokes && _highlightStrokeIdx == null) {
      setState(() => _stopStrokeAnimation());
      return;
    }

    final secPerStroke = widget.appState.strokeAnimSeconds;
    final totalMs = (medians.length * secPerStroke * 1000).clamp(1000, 60000);
    _strokeAnimController.duration = Duration(milliseconds: totalMs);
    setState(() {
      _isSelfTestMode = false;
      _showColoredCheckChar = false;
      _isAnimatingStrokes = true;
      _highlightStrokeIdx = null;
    });
    _strokeAnimController.forward(from: 0.0);
  }

  void _previewSingleStroke(int strokeIdx) {
    final medians = _currentMedians;
    setState(() => _activeStep = strokeIdx);
    if (medians == null || strokeIdx >= medians.length) return;

    HapticFeedback.lightImpact();
    _strokeAnimController.stop();
    final secPerStroke = widget.appState.strokeAnimSeconds;
    _strokeAnimController.duration =
        Duration(milliseconds: (secPerStroke * 1000).clamp(800, 5000));
    setState(() {
      _isSelfTestMode = false;
      _showColoredCheckChar = false;
      _isAnimatingStrokes = true;
      _highlightStrokeIdx = strokeIdx;
    });
    _strokeAnimController.forward(from: 0.0);
  }

  void _switchCourse(String levelKey) {
    _flipController.reset();
    _stopStrokeAnimation();
    setState(() {
      _selectedLevelKey = levelKey;
      _chapterIdx = 0;
      _charIdx = 0;
      _activeStep = 0;
      _strokes.clear();
      _currentStroke = [];
      _isSelfTestMode = false;
      _showColoredCheckChar = false;
    });
  }

  void _selectChar(int idx) {
    _flipController.reset();
    _stopStrokeAnimation();
    setState(() {
      _charIdx = idx;
      _activeStep = 0;
      _strokes.clear();
      _currentStroke = [];
      _isSelfTestMode = false;
      _showColoredCheckChar = false;
    });
  }

  void _toggleFlipSelfTest() {
    HapticFeedback.selectionClick();
    _stopStrokeAnimation();
    final nextMode = !_isSelfTestMode;
    if (nextMode) {
      _flipController.forward();
    } else {
      _flipController.reverse();
    }
    setState(() {
      _isSelfTestMode = nextMode;
      _strokes.clear();
      _currentStroke = [];
      _activeStep = 0;
      _showColoredCheckChar = false;
    });
  }

  void _revealColoredReference() {
    HapticFeedback.lightImpact();
    setState(() => _showColoredCheckChar = !_showColoredCheckChar);
  }

  Widget _buildBrushChip(String label, double width, bool isDark) {
    final selected = _brushWidth == width;
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: () => setState(() => _brushWidth = width),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
        decoration: BoxDecoration(
          color: selected
              ? kImperialRed
              : (isDark ? kNightCard : Colors.grey.shade200),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.bold,
            color: selected
                ? Colors.white
                : (isDark ? Colors.white70 : Colors.black87),
          ),
        ),
      ),
    );
  }

  Widget _buildCourseSelector(VocabRepository repo) {
    return SizedBox(
      height: 46,
      child: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        scrollDirection: Axis.horizontal,
        children: [
          ChoiceChip(
            label: const Text('HSK 1–2 (300)'),
            selected: _selectedLevelKey == 'hsk12',
            onSelected: (_) => _switchCourse('hsk12'),
          ),
          if (repo.hanziHsk3Chapters.isNotEmpty) ...[
            const SizedBox(width: 6),
            ChoiceChip(
              label: const Text('HSK 3 Hanzi'),
              selected: _selectedLevelKey == 'hsk3',
              onSelected: (_) => _switchCourse('hsk3'),
            ),
          ],
          if (repo.hanziHsk4Chapters.isNotEmpty) ...[
            const SizedBox(width: 6),
            ChoiceChip(
              label: const Text('HSK 4 Hanzi'),
              selected: _selectedLevelKey == 'hsk4',
              onSelected: (_) => _switchCourse('hsk4'),
            ),
          ],
          if (repo.hanziHsk5Chapters.isNotEmpty) ...[
            const SizedBox(width: 6),
            ChoiceChip(
              label: const Text('HSK 5 Hanzi'),
              selected: _selectedLevelKey == 'hsk5',
              onSelected: (_) => _switchCourse('hsk5'),
            ),
          ],
          if (repo.hanziHsk6Chapters.isNotEmpty) ...[
            const SizedBox(width: 6),
            ChoiceChip(
              label: const Text('HSK 6 Hanzi'),
              selected: _selectedLevelKey == 'hsk6',
              onSelected: (_) => _switchCourse('hsk6'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildChapterSelector() {
    return SizedBox(
      height: 44,
      child: ListView.separated(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        scrollDirection: Axis.horizontal,
        itemCount: _chapters.length,
        separatorBuilder: (_, __) => const SizedBox(width: 8),
        itemBuilder: (_, i) {
          final selected = i == _chapterIdx;
          return ChoiceChip(
            label: Text(_chapters[i].title.split(':').first),
            selected: selected,
            onSelected: (_) {
              _flipController.reset();
              _stopStrokeAnimation();
              setState(() {
                _chapterIdx = i;
                _charIdx = 0;
                _activeStep = 0;
                _strokes.clear();
                _currentStroke = [];
                _isSelfTestMode = false;
                _showColoredCheckChar = false;
              });
            },
          );
        },
      ),
    );
  }

  Widget _buildCharSelector(bool isDark) {
    return SizedBox(
      height: 52,
      child: ListView.separated(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        scrollDirection: Axis.horizontal,
        itemCount: _chapter.characters.length,
        separatorBuilder: (_, __) => const SizedBox(width: 8),
        itemBuilder: (_, i) {
          final c = _chapter.characters[i];
          final selected = i == _charIdx;
          return InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: () => _selectChar(i),
            child: Container(
              width: 44,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: selected
                    ? kImperialRed
                    : (isDark ? kNightCard : Colors.white),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: selected ? kImperialRed : Colors.black12,
                ),
              ),
              child: Text(
                c.char,
                style: TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.bold,
                  color: selected
                      ? Colors.white
                      : (isDark ? Colors.white : Colors.black87),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildCharInfoCard(HanziCourseChar currentChar, bool isDark) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 4),
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: isDark ? kNightCard : kWarmCream,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: isDark ? Colors.white12 : const Color(0xFFE5DCCB),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => TtsService.instance.speak(currentChar.char),
                child: Container(
                  width: 50,
                  height: 50,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: kImperialRed.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: kImperialRed.withValues(alpha: 0.35),
                    ),
                  ),
                  child: Text(
                    currentChar.char,
                    style: const TextStyle(
                      fontSize: 28,
                      fontWeight: FontWeight.bold,
                      color: kImperialRed,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      currentChar.pron.isNotEmpty
                          ? '${currentChar.pinyin} (${currentChar.pron}) • ${currentChar.bn}'
                          : '${currentChar.pinyin} • ${currentChar.bn}',
                      style: const TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      'মোট স্ট্রোক: ${currentChar.strokes}টি • আপনার টান: ${_strokes.length}',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: isDark ? Colors.white70 : Colors.black87,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: 'Listen Pronunciation',
                icon:
                    const Icon(Icons.volume_up_rounded, color: kImperialRed),
                onPressed: () => TtsService.instance.speak(currentChar.char),
              ),
            ],
          ),
          if (currentChar.steps.isNotEmpty) ...[
            const SizedBox(height: 8),
            SizedBox(
              height: 50,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: currentChar.steps.length,
                separatorBuilder: (_, __) => const SizedBox(width: 7),
                itemBuilder: (_, sIdx) {
                  final active = sIdx == _activeStep;
                  final done = sIdx < _strokes.length;
                  final sColor = _colorForStep(sIdx);
                  return InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () => _previewSingleStroke(sIdx),
                    child: Container(
                      width: 46,
                      height: 48,
                      decoration: BoxDecoration(
                        color: active
                            ? sColor
                            : (done
                                ? sColor.withValues(alpha: 0.16)
                                : (isDark ? Colors.black26 : Colors.white)),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: sColor,
                          width: active ? 2.2 : 1.3,
                        ),
                      ),
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          Positioned(
                            top: 2,
                            left: 4,
                            child: Text(
                              '${sIdx + 1}',
                              style: TextStyle(
                                fontSize: 9.5,
                                fontWeight: FontWeight.bold,
                                color: active ? Colors.white : sColor,
                              ),
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.only(top: 5),
                            child: Text(
                              currentChar.steps[sIdx],
                              style: TextStyle(
                                fontSize: 21,
                                fontWeight: FontWeight.bold,
                                color: active
                                    ? Colors.white
                                    : (isDark ? Colors.white : Colors.black87),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildToolbarRow(List<dynamic>? currentMedians, bool isDark) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            Text(
              'কলম:',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: isDark ? Colors.white70 : Colors.black87,
              ),
            ),
            const SizedBox(width: 5),
            _buildBrushChip('চিকন', 7.0, isDark),
            const SizedBox(width: 4),
            _buildBrushChip('মাঝারি', 13.0, isDark),
            const SizedBox(width: 4),
            _buildBrushChip('মোটা', 20.0, isDark),
            const SizedBox(width: 10),
            if (currentMedians != null) ...[
              InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: _toggleStrokeAnimation,
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color:
                        (_isAnimatingStrokes && _highlightStrokeIdx == null)
                            ? kImperialRed
                            : kImperialRed.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: kImperialRed),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        (_isAnimatingStrokes && _highlightStrokeIdx == null)
                            ? Icons.stop_rounded
                            : Icons.play_arrow_rounded,
                        size: 15,
                        color: (_isAnimatingStrokes &&
                                _highlightStrokeIdx == null)
                            ? Colors.white
                            : kImperialRed,
                      ),
                      const SizedBox(width: 3),
                      Text(
                        (_isAnimatingStrokes && _highlightStrokeIdx == null)
                            ? 'থামান'
                            : 'অ্যানিমেশন',
                        style: TextStyle(
                          fontSize: 11.2,
                          fontWeight: FontWeight.bold,
                          color: (_isAnimatingStrokes &&
                                  _highlightStrokeIdx == null)
                              ? Colors.white
                              : kImperialRed,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 6),
            ],
            InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () =>
                  setState(() => _colorByStrokeOrder = !_colorByStrokeOrder),
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: _colorByStrokeOrder
                      ? _colorForStep(_activeStep).withValues(alpha: 0.16)
                      : (isDark ? kNightCard : Colors.grey.shade200),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: _colorByStrokeOrder
                        ? _colorForStep(_activeStep)
                        : Colors.transparent,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.palette_rounded,
                      size: 14,
                      color: _colorByStrokeOrder
                          ? _colorForStep(_activeStep)
                          : (isDark ? Colors.white60 : Colors.black54),
                    ),
                    const SizedBox(width: 3),
                    Text(
                      _colorByStrokeOrder ? 'রঙিন' : 'কালো',
                      style: TextStyle(
                        fontSize: 11.2,
                        fontWeight: FontWeight.bold,
                        color: _colorByStrokeOrder
                            ? _colorForStep(_activeStep)
                            : (isDark ? Colors.white60 : Colors.black54),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDrawingCanvas(
    HanziCourseChar currentChar,
    int stepCount,
    List<dynamic>? currentMedians,
    bool isDark,
  ) {
    return Center(
      child: AnimatedBuilder(
        animation: _flipAnimation,
        builder: (context, child) {
          final angle = _flipAnimation.value * math.pi;
          final isBack = angle > math.pi / 2;
          return Transform(
            alignment: Alignment.center,
            transform: Matrix4.identity()
              ..setEntry(3, 2, 0.001)
              ..rotateY(angle),
            child: Transform(
              alignment: Alignment.center,
              transform: Matrix4.identity()..rotateY(isBack ? math.pi : 0.0),
              child: child,
            ),
          );
        },
        child: AspectRatio(
          aspectRatio: 1.0,
          child: Container(
            margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            decoration: BoxDecoration(
              color: isDark ? const Color(0xFF191919) : Colors.white,
              border: Border.all(
                color:
                    _isSelfTestMode ? const Color(0xFF2E7D32) : kImperialRed,
                width: 2.2,
              ),
              borderRadius: BorderRadius.circular(14),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: GestureDetector(
                onPanStart: (details) {
                  if (_isAnimatingStrokes || _highlightStrokeIdx != null) {
                    _stopStrokeAnimation();
                  }
                  setState(() {
                    _currentStroke = [details.localPosition];
                    _strokes.add(_currentStroke);
                  });
                },
                onPanUpdate: (details) {
                  setState(() {
                    _currentStroke.add(details.localPosition);
                  });
                },
                onPanEnd: (_) {
                  setState(() {
                    _currentStroke = [];
                    if (stepCount > 0) {
                      _activeStep = _strokes.length.clamp(0, stepCount - 1);
                    }
                  });
                },
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final boxSize =
                        math.min(constraints.maxWidth, constraints.maxHeight);
                    return Stack(
                      alignment: Alignment.center,
                      children: [
                        if (!_isSelfTestMode && !_showColoredCheckChar)
                          IgnorePointer(
                            child: Text(
                              currentChar.char,
                              style: TextStyle(
                                fontSize: boxSize * 0.72,
                                height: 1.0,
                                fontWeight: FontWeight.w500,
                                color: isDark
                                    ? Colors.white.withValues(alpha: 0.14)
                                    : Colors.black.withValues(alpha: 0.13),
                              ),
                            ),
                          ),
                        if (_showColoredCheckChar)
                          IgnorePointer(
                            child: Text(
                              currentChar.char,
                              style: TextStyle(
                                fontSize: boxSize * 0.72,
                                height: 1.0,
                                fontWeight: FontWeight.bold,
                                color: kImperialRed.withValues(
                                    alpha: isDark ? 0.55 : 0.42),
                              ),
                            ),
                          ),
                        AnimatedBuilder(
                          animation: _strokeAnimController,
                          builder: (_, __) => CustomPaint(
                            painter: _HanziPadPainter(
                              strokes: _strokes,
                              strokeColor:
                                  isDark ? Colors.white : Colors.black87,
                              strokeWidth: _brushWidth,
                              colorByStrokeOrder: _colorByStrokeOrder,
                              showDiagonalGuides: true,
                              guideMedians:
                                  _isAnimatingStrokes ? currentMedians : null,
                              guideProgress: _strokeAnimController.value,
                              highlightStrokeIdx: _highlightStrokeIdx,
                            ),
                            size: Size.infinite,
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBottomActionBar(int stepCount) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 4, 10, 10),
      child: Row(
        children: [
          IconButton(
            tooltip: 'Undo',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.undo_rounded),
            onPressed: _strokes.isEmpty
                ? null
                : () => setState(() {
                      _strokes.removeLast();
                      if (stepCount > 0) {
                        _activeStep = _strokes.length.clamp(0, stepCount - 1);
                      }
                    }),
          ),
          IconButton(
            tooltip: 'Clear',
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.delete_outline_rounded),
            onPressed: (_strokes.isEmpty &&
                    !_showColoredCheckChar &&
                    !_isAnimatingStrokes)
                ? null
                : () => setState(() {
                      _strokes.clear();
                      _currentStroke = [];
                      _activeStep = 0;
                      _showColoredCheckChar = false;
                      _stopStrokeAnimation();
                    }),
          ),
          const SizedBox(width: 4),
          Expanded(
            flex: 3,
            child: OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                foregroundColor: _isSelfTestMode
                    ? kImperialRed
                    : const Color(0xFF2E7D32),
                side: BorderSide(
                  color: _isSelfTestMode
                      ? kImperialRed
                      : const Color(0xFF2E7D32),
                ),
                padding:
                    const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
              ),
              onPressed: _toggleFlipSelfTest,
              icon: const Icon(Icons.flip_rounded, size: 17),
              label: Text(
                _isSelfTestMode ? 'দেখে লিখুন' : 'নিজে লিখুন',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            flex: 2,
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: _showColoredCheckChar
                    ? const Color(0xFF2E7D32)
                    : kImperialRed,
                padding:
                    const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
              ),
              onPressed: _revealColoredReference,
              icon: const Icon(Icons.visibility_rounded, size: 16),
              label: const Text('Check', style: TextStyle(fontSize: 12)),
            ),
          ),
          const SizedBox(width: 6),
          OutlinedButton(
            style: OutlinedButton.styleFrom(
              padding:
                  const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            ),
            onPressed: _charIdx < _chapter.characters.length - 1
                ? () => _selectChar(_charIdx + 1)
                : (_chapterIdx < _chapters.length - 1
                    ? () {
                        _flipController.reset();
                        setState(() {
                          _chapterIdx++;
                          _selectChar(0);
                        });
                      }
                    : null),
            child: const Text('Next', style: TextStyle(fontSize: 12)),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = widget.appState.isDarkMode;
    final repo = VocabRepository.instance;
    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;

    if (_chapters.isEmpty) {
      return Scaffold(
        appBar: AppBar(title: const Text('Hanzi Writing Course')),
        body: const Center(
          child: Padding(
            padding: EdgeInsets.all(24),
            child: Text(
              'Please ensure Hanzi course JSON files are present in assets/vocab/.',
              textAlign: TextAlign.center,
            ),
          ),
        ),
      );
    }

    final currentChar = _char;
    final stepCount = currentChar.steps.length;
    final currentMedians = _currentMedians;

    return Scaffold(
      appBar: AppBar(
        toolbarHeight: isLandscape ? 42 : null,
        title: Text(
          'Hanzi Writing (${_charIdx + 1}/${_chapter.characters.length})',
          style: isLandscape ? const TextStyle(fontSize: 16) : null,
        ),
      ),
      body: isLandscape
          // ------------------------------------------------------------------
          // LANDSCAPE MODE: Split View (বামপাশে তথ্য, ডানপাশে বড় গ্রিড ও বাটন)
          // ------------------------------------------------------------------
          ? Row(
              children: [
                Expanded(
                  flex: 5,
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _buildCourseSelector(repo),
                        _buildChapterSelector(),
                        _buildCharSelector(isDark),
                        _buildCharInfoCard(currentChar, isDark),
                        const SizedBox(height: 4),
                        _buildToolbarRow(currentMedians, isDark),
                      ],
                    ),
                  ),
                ),
                const VerticalDivider(width: 1),
                Expanded(
                  flex: 6,
                  child: Column(
                    children: [
                      Expanded(
                        child: _buildDrawingCanvas(
                          currentChar,
                          stepCount,
                          currentMedians,
                          isDark,
                        ),
                      ),
                      _buildBottomActionBar(stepCount),
                    ],
                  ),
                ),
              ],
            )
          // ------------------------------------------------------------------
          // PORTRAIT MODE: আগের মতোই স্বাভাবিক লম্বালম্বি লেআউট
          // ------------------------------------------------------------------
          : Column(
              children: [
                _buildCourseSelector(repo),
                _buildChapterSelector(),
                _buildCharSelector(isDark),
                _buildCharInfoCard(currentChar, isDark),
                _buildToolbarRow(currentMedians, isDark),
                Expanded(
                  child: _buildDrawingCanvas(
                    currentChar,
                    stepCount,
                    currentMedians,
                    isDark,
                  ),
                ),
                _buildBottomActionBar(stepCount),
              ],
            ),
    );
  }
}

class _HanziPadPainter extends CustomPainter {
  final List<List<Offset>> strokes;
  final Color strokeColor;
  final double strokeWidth;
  final bool colorByStrokeOrder;
  final bool showDiagonalGuides;
  final List<dynamic>? guideMedians;
  final double guideProgress;
  final int? highlightStrokeIdx;

  _HanziPadPainter({
    required this.strokes,
    required this.strokeColor,
    this.strokeWidth = 13.0,
    this.colorByStrokeOrder = true,
    this.showDiagonalGuides = true,
    this.guideMedians,
    this.guideProgress = 0.0,
    this.highlightStrokeIdx,
  });

  void _drawDashedLine(
    Canvas canvas,
    Offset p1,
    Offset p2,
    Paint paint, {
    double dashLen = 6,
    double gapLen = 5,
  }) {
    final dx = p2.dx - p1.dx;
    final dy = p2.dy - p1.dy;
    final totalLen = math.sqrt(dx * dx + dy * dy);
    if (totalLen == 0) return;
    final ux = dx / totalLen;
    final uy = dy / totalLen;
    double dist = 0;
    while (dist < totalLen) {
      final start = Offset(p1.dx + ux * dist, p1.dy + uy * dist);
      final endDist = math.min(dist + dashLen, totalLen);
      final end = Offset(p1.dx + ux * endDist, p1.dy + uy * endDist);
      canvas.drawLine(start, end, paint);
      dist += dashLen + gapLen;
    }
  }

  Offset _mapMedianPoint(List<dynamic> pt, Size size) {
    final x = (pt[0] as num).toDouble();
    final y = (pt[1] as num).toDouble();
    final scale = math.min(size.width, size.height) / 1024.0;
    final dx = (size.width - 1024.0 * scale) / 2.0;
    final dy = (size.height - 1024.0 * scale) / 2.0;
    final mappedY = 900.0 - y;
    return Offset(dx + x * scale, dy + mappedY * scale);
  }

  Path _buildPartialPath(List<Offset> mapped, double t) {
    final path = Path()..moveTo(mapped.first.dx, mapped.first.dy);
    final maxSeg = (mapped.length - 1) * t;
    final fullSegs = maxSeg.floor();
    final frac = maxSeg - fullSegs;

    for (int i = 1; i <= fullSegs && i < mapped.length; i++) {
      path.lineTo(mapped[i].dx, mapped[i].dy);
    }
    if (fullSegs + 1 < mapped.length && frac > 0) {
      final p0 = mapped[fullSegs];
      final p1 = mapped[fullSegs + 1];
      path.lineTo(
        p0.dx + (p1.dx - p0.dx) * frac,
        p0.dy + (p1.dy - p0.dy) * frac,
      );
    }
    return path;
  }

  void _drawAnimatedMedians(Canvas canvas, Size size) {
    final medians = guideMedians;
    if (medians == null || medians.isEmpty) return;

    final totalStrokes = medians.length;

    if (highlightStrokeIdx != null) {
      final target = highlightStrokeIdx!;
      for (int s = 0; s < totalStrokes; s++) {
        final strokePts = medians[s];
        if (strokePts is! List || strokePts.length < 2) continue;

        final mapped = strokePts
            .whereType<List>()
            .map((p) => _mapMedianPoint(p, size))
            .toList();
        if (mapped.length < 2) continue;

        if (s < target) {
          final paint = Paint()
            ..color = Colors.grey.withValues(alpha: 0.35)
            ..strokeWidth = (strokeWidth * 0.85).clamp(7.0, 16.0)
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round
            ..style = PaintingStyle.stroke;
          canvas.drawPath(_buildPartialPath(mapped, 1.0), paint);
        } else if (s == target) {
          final t = guideProgress.clamp(0.0, 1.0);
          if (t > 0) {
            final paint = Paint()
              ..color = kHanziStrokeColors[s % kHanziStrokeColors.length]
              ..strokeWidth = (strokeWidth * 1.1).clamp(10.0, 20.0)
              ..strokeCap = StrokeCap.round
              ..strokeJoin = StrokeJoin.round
              ..style = PaintingStyle.stroke;
            canvas.drawPath(_buildPartialPath(mapped, t), paint);
          }
        }
      }
      return;
    }

    if (guideProgress <= 0) return;
    final scaledProgress = guideProgress * totalStrokes;

    for (int s = 0; s < totalStrokes; s++) {
      final strokePts = medians[s];
      if (strokePts is! List || strokePts.length < 2) continue;

      final rawT = (scaledProgress - s).clamp(0.0, 1.0);
      if (rawT <= 0) break;
      final strokeT = (rawT / 0.75).clamp(0.0, 1.0);

      final mapped = strokePts
          .whereType<List>()
          .map((p) => _mapMedianPoint(p, size))
          .toList();
      if (mapped.length < 2) continue;

      final paint = Paint()
        ..color = kHanziStrokeColors[s % kHanziStrokeColors.length]
            .withValues(alpha: 0.88)
        ..strokeWidth = (strokeWidth * 0.95).clamp(8.0, 18.0)
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..style = PaintingStyle.stroke;

      canvas.drawPath(_buildPartialPath(mapped, strokeT), paint);
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    final guidePaint = Paint()
      ..color = Colors.red.withValues(alpha: 0.28)
      ..strokeWidth = 1.2;

    _drawDashedLine(
      canvas,
      Offset(0, size.height / 2),
      Offset(size.width, size.height / 2),
      guidePaint,
    );
    _drawDashedLine(
      canvas,
      Offset(size.width / 2, 0),
      Offset(size.width / 2, size.height),
      guidePaint,
    );

    if (showDiagonalGuides) {
      final diagPaint = Paint()
        ..color = Colors.red.withValues(alpha: 0.22)
        ..strokeWidth = 1.1;
      _drawDashedLine(
        canvas,
        Offset.zero,
        Offset(size.width, size.height),
        diagPaint,
      );
      _drawDashedLine(
        canvas,
        Offset(size.width, 0),
        Offset(0, size.height),
        diagPaint,
      );
    }

    if (guideMedians != null) {
      _drawAnimatedMedians(canvas, size);
    }

    for (int s = 0; s < strokes.length; s++) {
      final stroke = strokes[s];
      if (stroke.length < 2) continue;

      final paint = Paint()
        ..color = colorByStrokeOrder
            ? kHanziStrokeColors[s % kHanziStrokeColors.length]
            : strokeColor
        ..strokeWidth = strokeWidth
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..style = PaintingStyle.stroke;

      final path = Path()..moveTo(stroke.first.dx, stroke.first.dy);
      for (int i = 1; i < stroke.length; i++) {
        path.lineTo(stroke[i].dx, stroke[i].dy);
      }
      canvas.drawPath(path, paint);
    }
  }

  @override
  bool shouldRepaint(covariant _HanziPadPainter oldDelegate) => true;
}

// ============================================================================
// 11. FAVORITES SCREEN (INCLUDING WORD WHEEL SAVED WORDS)
// ============================================================================

class FavoritesScreen extends StatelessWidget {
  final AppState appState;
  const FavoritesScreen({super.key, required this.appState});

  List<VocabWord> _collectAllSavedWords(
      VocabRepository repo, Set<String> favKeys) {
    final result = <VocabWord>[];

    // 1. Standard HSK / Department / Daily words
    for (final w in repo.allWords) {
      if (favKeys.contains(w.uniqueKey)) {
        result.add(w);
      }
    }

    // 2. Saved words from Hanzi Word Wheels
    for (final cat in repo.wordWheelCategories) {
      for (final chart in cat.charts) {
        for (final item in chart.items) {
          final wheelKey = 'wheel_${chart.id}::${item.word}::${item.pinyin}';
          if (favKeys.contains(wheelKey)) {
            result.add(
              VocabWord(
                hanzi: item.word,
                pinyin: item.pinyin,
                en: item.en,
                bn: item.bn,
                pron: item.formula,
                tag: chart.root,
                groupId: 'wheel_${chart.id}',
                groupTitle: 'Word Wheel (${chart.root})',
              ),
            );
          }
        }
      }
    }

    return result;
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: appState,
      builder: (context, _) {
        final repo = VocabRepository.instance;
        final favSlices = appState.favoriteSliceKeys
            .map((k) => repo.resolvePinnedSlice(k))
            .whereType<PinnedVocabSlice>()
            .toList();
        final favWords =
            _collectAllSavedWords(repo, appState.favoriteWordKeys);

        return DefaultTabController(
          length: 2,
          child: Scaffold(
            appBar: AppBar(
              title: const Text('My Favorites'),
              bottom: const TabBar(
                labelColor: Colors.white,
                unselectedLabelColor: Colors.white70,
                indicatorColor: Colors.amber,
                tabs: [
                  Tab(text: 'Pinned Lessons'),
                  Tab(text: 'Saved Words'),
                ],
              ),
            ),
            body: TabBarView(
              children: [
                favSlices.isEmpty
                    ? const Center(
                        child: Padding(
                          padding: EdgeInsets.all(24),
                          child: Text(
                            'Select any lesson or category chip inside a vocabulary list and tap the star icon to pin it here.',
                            textAlign: TextAlign.center,
                          ),
                        ),
                      )
                    : ListView.builder(
                        padding: const EdgeInsets.all(14),
                        itemCount: favSlices.length,
                        itemBuilder: (_, i) {
                          final s = favSlices[i];
                          return Card(
                            child: ListTile(
                              leading: const Icon(Icons.star_rounded,
                                  color: Colors.amber),
                              title: Text(
                                s.displayTitle,
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold),
                              ),
                              subtitle: Text('${s.words.length} Words'),
                              trailing: const Icon(Icons.chevron_right_rounded),
                              onTap: () => Navigator.push(
                                context,
                                MaterialPageRoute(
                                  builder: (_) => VocabListScreen(
                                    group: s.group,
                                    appState: appState,
                                    initialTag: s.tag,
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                favWords.isEmpty
                    ? const Center(
                        child: Text(
                            'Tap the star icon on any word to save it here.'),
                      )
                    : Column(
                        children: [
                          Padding(
                            padding: const EdgeInsets.fromLTRB(14, 10, 14, 0),
                            child: SizedBox(
                              width: double.infinity,
                              child: FilledButton.icon(
                                style: FilledButton.styleFrom(
                                  backgroundColor: kImperialRed,
                                ),
                                onPressed: () {
                                  Navigator.push(
                                    context,
                                    MaterialPageRoute(
                                      builder: (_) => FlashcardPracticeScreen(
                                        title: 'Saved Words',
                                        words: favWords,
                                      ),
                                    ),
                                  );
                                },
                                icon: const Icon(Icons.style_rounded),
                                label: Text(
                                    'Flashcard Practice (${favWords.length})'),
                              ),
                            ),
                          ),
                          Expanded(
                            child: ListView.builder(
                              padding: const EdgeInsets.all(14),
                              itemCount: favWords.length,
                              itemBuilder: (_, i) => VocabCardWidget(
                                word: favWords[i],
                                appState: appState,
                                showSourceBadge: true,
                                showWriteButton: true,
                              ),
                            ),
                          ),
                        ],
                      ),
              ],
            ),
          ),
        );
      },
    );
  }
}

// ============================================================================
// 12. COURSE DETAIL SCREEN (3D CARDS + HSK 2 REAL-LIFE DIALOGUES & PARAGRAPHS)
// ============================================================================

class CourseDetailScreen extends StatefulWidget {
  final HskCourseItem course;
  final AppState appState;

  const CourseDetailScreen({
    super.key,
    required this.course,
    required this.appState,
  });

  @override
  State<CourseDetailScreen> createState() => _CourseDetailScreenState();
}

class _CourseDetailScreenState extends State<CourseDetailScreen> {
  late bool _pdfReady;
  late bool _audioReady;
  late Map<String, List<File>> _lessonTracks;
  int _lastKnownVersion = -1;

  @override
  void initState() {
    super.initState();
    _pdfReady = widget.appState.cachedPdfReady.contains(widget.course.id);
    _audioReady = widget.appState.cachedAudioReady.contains(widget.course.id);
    _lessonTracks = Map<String, List<File>>.from(
      widget.appState.cachedLessonTracks[widget.course.id] ?? const {},
    );
    _lastKnownVersion = widget.appState.offlineVersionCounter;
    _checkLocalFiles();
  }

  Future<Directory> _courseDir() async {
    final base = await getApplicationDocumentsDirectory();
    final dir = Directory('${base.path}/hsk_offline/${widget.course.id}');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  Future<void> _checkLocalFiles() async {
    final dir = await _courseDir();
    final pdfFile = File('${dir.path}/${widget.course.primaryPdfName}');
    final grouped = await scanCourseAudioTracks(widget.course.id);
    final pdfExists = pdfFile.existsSync();
    final audioExists = grouped.isNotEmpty;

    await widget.appState.syncCourseOfflineCache(
      courseId: widget.course.id,
      pdfExists: pdfExists,
      lessonTracks: grouped,
    );

    if (!mounted) return;
    setState(() {
      _pdfReady = pdfExists;
      _audioReady = audioExists;
      _lessonTracks = grouped;
    });
  }

  String _normalizeKey(String input) {
    return input
        .toLowerCase()
        .replaceAll('—', '')
        .replaceAll('-', '')
        .replaceAll('_', '')
        .replaceAll('part', '')
        .replaceAll(' ', '');
  }

  bool _isHsk2Course() => _normalizeKey(widget.course.id) == 'hsk2';

  VocabGroup? _findMatchingVocabGroup() {
    final id = widget.course.id.toLowerCase();
    final title = widget.course.title.toLowerCase();
    final normId = _normalizeKey(id);
    final normTitle = _normalizeKey(title);
    final hskGroups = VocabRepository.instance.bySection('hsk');

    for (final g in hskGroups) {
      final normGid = _normalizeKey(g.id);
      final normGtitle = _normalizeKey(g.title);
      if (normGid == normId ||
          normGid == normTitle ||
          normGtitle.contains(normTitle) ||
          normTitle.contains(normGid)) {
        return g;
      }
    }

    for (final key in ['4a', '4b', '5a', '5b', '6a', '6b']) {
      if (normId.contains(key) || normTitle.contains(key)) {
        final formatted = 'hsk${key[0]}_${key[1]}';
        final direct = VocabRepository.instance.byId(formatted) ??
            VocabRepository.instance.byId('hsk$key');
        if (direct != null) return direct;
      }
    }

    for (final level in ['1', '2', '3']) {
      if (normId == 'hsk$level' ||
          normTitle == 'hsk$level' ||
          (id.contains(level) && !id.contains('10'))) {
        return VocabRepository.instance.byId('hsk$level');
      }
    }
    return null;
  }

  List<VocabWord> _extractVerbs(VocabGroup group) {
    return group.words.where((w) {
      final pos = w.posType.name.toLowerCase();
      return pos == 'verb' || pos == 'v' || pos.contains('verb');
    }).toList();
  }

  List<DialogueChapter> _findMatchingDialogues() {
    final repo = VocabRepository.instance;
    final normId = _normalizeKey(widget.course.id);
    final normTitle = _normalizeKey(widget.course.title);
    if (normId.contains('hsk1') && !normId.contains('10')) {
      return repo.hsk1DialogueChapters;
    }
    if (normId.contains('hsk2')) return repo.hsk2DialogueChapters;
    if (normId.contains('hsk3')) return repo.hsk3DialogueChapters;
    if (normId.contains('4a') || normTitle.contains('4a')) {
      return repo.hsk4aDialogueChapters;
    }
    if (normId.contains('4b') || normTitle.contains('4b')) {
      return repo.hsk4bDialogueChapters;
    }
    return [];
  }

  List<TensePatternItem> _findMatchingTensePatterns() {
    final normId = _normalizeKey(widget.course.id);
    final map = VocabRepository.instance.tensePatternsByLevel;
    if (normId == 'hsk1') return map['hsk1'] ?? [];
    if (normId == 'hsk2') return map['hsk2'] ?? [];
    if (normId == 'hsk3') return map['hsk3'] ?? [];
    if (normId == 'hsk4a') return map['hsk4a'] ?? [];
    if (normId == 'hsk4b') return map['hsk4b'] ?? [];
    return [];
  }

  bool _supportsHanziWriting() {
    final normId = _normalizeKey(widget.course.id);
    final normTitle = _normalizeKey(widget.course.title);
    for (final lvl in ['1', '2', '3', '4', '5', '6']) {
      if (normId.contains('hsk$lvl') || normTitle.contains('hsk$lvl')) {
        return true;
      }
    }
    return true;
  }

  Widget _build3dCard({
    required bool isDark,
    required IconData icon,
    required String title,
    required String subtitle,
    Widget? trailing,
    VoidCallback? onTap,
    Widget? bottomWidget,
  }) {
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Container(
              padding: const EdgeInsets.all(11),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [kImperialRed, kImperialDeepRed],
                ),
                borderRadius: BorderRadius.circular(13),
                border: Border.all(color: kImperialGold, width: 1),
              ),
              child: Icon(icon, color: Colors.white, size: 22),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      fontSize: 15.5,
                      fontWeight: FontWeight.bold,
                      color: isDark ? Colors.white : const Color(0xFF4A070B),
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    subtitle,
                    style: TextStyle(
                      fontSize: 12.2,
                      color: isDark ? Colors.white70 : Colors.black87,
                    ),
                  ),
                ],
              ),
            ),
            if (trailing != null) ...[
              const SizedBox(width: 8),
              trailing,
            ] else
              Icon(
                Icons.chevron_right_rounded,
                color: isDark ? Colors.white54 : kImperialRed,
                size: 26,
              ),
          ],
        ),
        if (bottomWidget != null) ...[
          const SizedBox(height: 10),
          bottomWidget,
        ],
      ],
    );

    if (isDark) {
      return InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(15),
          decoration: BoxDecoration(
            color: kNightCard,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: Colors.white12),
          ),
          child: content,
        ),
      );
    }

    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.all(15),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(18),
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              Color(0xFFFFFBF2),
              Color(0xFFF6E7CE),
            ],
          ),
          border: Border.all(
            color: kImperialRed.withValues(alpha: 0.55),
            width: 1.4,
          ),
          boxShadow: [
            BoxShadow(
              color: kImperialRed.withValues(alpha: 0.20),
              offset: const Offset(0, 4),
              blurRadius: 0,
            ),
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.08),
              offset: const Offset(0, 7),
              blurRadius: 12,
            ),
          ],
        ),
        child: content,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.appState,
      builder: (context, _) {
        if (_lastKnownVersion != widget.appState.offlineVersionCounter) {
          _lastKnownVersion = widget.appState.offlineVersionCounter;
          Future.microtask(_checkLocalFiles);
        }

        final isDark = widget.appState.isDarkMode;
        final pdfTask =
            widget.appState.getTaskStatus(widget.course.id, isZip: false);
        final audioTask =
            widget.appState.getTaskStatus(widget.course.id, isZip: true);
        final pdfErr =
            widget.appState.downloadErrors['${widget.course.id}_pdf'];
        final audioErr =
            widget.appState.downloadErrors['${widget.course.id}_audio'];

        final lessonNames = _lessonTracks.keys.toList()..sort();
        final audioSubtitle = audioTask.isDownloading
            ? audioTask.statusText
            : (_audioReady
                ? (lessonNames.isNotEmpty
                    ? '${lessonNames.length} Lessons inside • Tap to open'
                    : 'Ready offline • Tap to open folder')
                : (audioErr != null
                    ? 'Failed: $audioErr'
                    : 'Download native audio pack (ZIP)'));

        final vocabGroup = _findMatchingVocabGroup();
        final verbList =
            vocabGroup != null ? _extractVerbs(vocabGroup) : <VocabWord>[];
        final dialogues = _findMatchingDialogues();
        final tensePatterns = _findMatchingTensePatterns();
        final showHanzi = _supportsHanziWriting();
        final repo = VocabRepository.instance;
        final showHsk2Extra = _isHsk2Course();

        return Scaffold(
          appBar: AppBar(title: Text(widget.course.title)),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              // 1. PDF Textbook 3D Card
              _build3dCard(
                isDark: isDark,
                icon: Icons.picture_as_pdf_rounded,
                title: '${widget.course.title} Textbook (PDF)',
                subtitle: pdfTask.isDownloading
                    ? pdfTask.statusText
                    : (_pdfReady
                        ? 'Ready offline • Tap to open reader'
                        : (pdfErr != null
                            ? 'Failed: $pdfErr'
                            : 'Download textbook for offline reading')),
                trailing: FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: kImperialRed,
                    padding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 8),
                  ),
                  onPressed: pdfTask.isDownloading
                      ? null
                      : () async {
                          if (_pdfReady) {
                            final dir = await _courseDir();
                            if (!context.mounted) return;
                            Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (_) => FastPdfReaderScreen(
                                  courseId: widget.course.id,
                                  title: widget.course.title,
                                  filePath:
                                      '${dir.path}/${widget.course.primaryPdfName}',
                                  lessonNames: lessonNames,
                                  lessonTracks: _lessonTracks,
                                  appState: widget.appState,
                                ),
                              ),
                            );
                          } else {
                            widget.appState.startBackgroundDownload(
                              course: widget.course,
                              isZip: false,
                            );
                          }
                        },
                  child: Text(
                    pdfTask.isDownloading
                        ? '...'
                        : (_pdfReady ? 'Open' : 'Download'),
                    style: const TextStyle(fontSize: 12.5),
                  ),
                ),
                bottomWidget: pdfTask.isDownloading
                    ? LinearProgressIndicator(
                        color: kImperialRed,
                        value: pdfTask.progress > 0 ? pdfTask.progress : null,
                      )
                    : null,
              ),
              const SizedBox(height: 14),

              // 2. Audio Lessons 3D Card
              _build3dCard(
                isDark: isDark,
                icon: Icons.folder_special_rounded,
                title: '${widget.course.title} Audio Lessons',
                subtitle: audioSubtitle,
                onTap: _audioReady && !audioTask.isDownloading
                    ? () async {
                        var tracks = _lessonTracks;
                        if (tracks.isEmpty) {
                          tracks =
                              await scanCourseAudioTracks(widget.course.id);
                        }
                        final names = tracks.keys.toList()..sort();
                        if (!context.mounted) return;
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => CourseAudioFolderScreen(
                              course: widget.course,
                              lessonNames: names,
                              lessonTracks: tracks,
                              appState: widget.appState,
                            ),
                          ),
                        );
                      }
                    : null,
                trailing: _audioReady
                    ? FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: kImperialRed,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 8),
                        ),
                        onPressed: () async {
                          var tracks = _lessonTracks;
                          if (tracks.isEmpty) {
                            tracks =
                                await scanCourseAudioTracks(widget.course.id);
                          }
                          final names = tracks.keys.toList()..sort();
                          if (!context.mounted) return;
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => CourseAudioFolderScreen(
                                course: widget.course,
                                lessonNames: names,
                                lessonTracks: tracks,
                                appState: widget.appState,
                              ),
                            ),
                          );
                        },
                        icon: const Icon(Icons.headphones_rounded, size: 16),
                        label:
                            const Text('Open', style: TextStyle(fontSize: 12.5)),
                      )
                    : FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: kImperialRed,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 14, vertical: 8),
                        ),
                        onPressed: audioTask.isDownloading
                            ? null
                            : () => widget.appState.startBackgroundDownload(
                                  course: widget.course,
                                  isZip: true,
                                ),
                        child: Text(
                          audioTask.isDownloading ? '...' : 'Download',
                          style: const TextStyle(fontSize: 12.5),
                        ),
                      ),
                bottomWidget: audioTask.isDownloading
                    ? LinearProgressIndicator(
                        color: kImperialRed,
                        value:
                            audioTask.progress > 0 ? audioTask.progress : null,
                      )
                    : null,
              ),

              if (vocabGroup != null ||
                  dialogues.isNotEmpty ||
                  tensePatterns.isNotEmpty ||
                  showHanzi ||
                  showHsk2Extra) ...[
                const SizedBox(height: 22),
                Padding(
                  padding: const EdgeInsets.only(left: 4, bottom: 10),
                  child: Text(
                    'Study Tools (${widget.course.title})',
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],

              // 3. Vocabulary Bank 3D Card (HSK 1–6B)
              if (vocabGroup != null) ...[
                _build3dCard(
                  isDark: isDark,
                  icon: Icons.menu_book_rounded,
                  title: '${widget.course.title} Vocabulary',
                  subtitle:
                      '${vocabGroup.words.length} Words • Pinyin, বাংলা ও TTS',
                  onTap: () {
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => VocabListScreen(
                          group: vocabGroup,
                          appState: widget.appState,
                        ),
                      ),
                    );
                  },
                ),
                const SizedBox(height: 14),
              ],

              // 4. Verbs (ভার্বসমূহ) 3D Card (HSK 1–6B)
              if (vocabGroup != null) ...[
                _build3dCard(
                  isDark: isDark,
                  icon: Icons.directions_run_rounded,
                  title: '${widget.course.title} Verbs (ভার্বসমূহ)',
                  subtitle: verbList.isNotEmpty
                      ? '${verbList.length} Verbs • শুধু ক্রিয়া তালিকা ও TTS'
                      : 'View level verbs • Pinyin, বাংলা ও TTS',
                  onTap: () {
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => VerbListScreen(
                          title: '${widget.course.title} Verbs (ভার্বসমূহ)',
                          verbs: verbList,
                          appState: widget.appState,
                        ),
                      ),
                    );
                  },
                ),
                const SizedBox(height: 14),
              ],

              // 5. Dialogues 3D Card (HSK 1–4B)
              if (dialogues.isNotEmpty) ...[
                _build3dCard(
                  isDark: isDark,
                  icon: Icons.forum_rounded,
                  title: '${widget.course.title} Dialogues',
                  subtitle:
                      '${dialogues.length} Chapters • New Words + বাংলা ও ইংরেজি',
                  onTap: () {
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => DialogueCourseScreen(
                          levelTitle: '${widget.course.title} Dialogues',
                          chapters: dialogues,
                          appState: widget.appState,
                        ),
                      ),
                    );
                  },
                ),
                const SizedBox(height: 14),
              ],

              // 5A. নতুন: HSK 2 — ৩০০টি রিয়েল-লাইফ মিনি ডায়ালগ
              if (showHsk2Extra) ...[
                _build3dCard(
                  isDark: isDark,
                  icon: Icons.record_voice_over_rounded,
                  title: '300 Real-Life Mini Dialogues',
                  subtitle:
                      '${repo.hsk2RealLifeDialogues.length} Dialogues • 25 Categories + TTS',
                  onTap: () {
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => RealLifeDialoguesScreen(
                          dialogues: repo.hsk2RealLifeDialogues,
                          appState: widget.appState,
                        ),
                      ),
                    );
                  },
                ),
                const SizedBox(height: 14),
              ],

              // 5B. নতুন: HSK 2 — ১০০টি লিসেনিং প্যারাগ্রাফ
              if (showHsk2Extra) ...[
                _build3dCard(
                  isDark: isDark,
                  icon: Icons.auto_stories_rounded,
                  title: '100 Listening Paragraphs',
                  subtitle:
                      '${repo.hsk2ListeningParagraphs.length} Short Stories • Hide/Show & TTS',
                  onTap: () {
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => ListeningParagraphsScreen(
                          paragraphs: repo.hsk2ListeningParagraphs,
                          appState: widget.appState,
                        ),
                      ),
                    );
                  },
                ),
                const SizedBox(height: 14),
              ],

              // 5C. Tense & Grammar Patterns 3D Card (HSK 1–4B)
              if (tensePatterns.isNotEmpty) ...[
                _build3dCard(
                  isDark: isDark,
                  icon: Icons.rule_rounded,
                  title: '${widget.course.title} Tense & Patterns',
                  subtitle:
                      '${tensePatterns.length} Patterns • ফর্মুলা, বাংলা ব্যাখ্যা ও TTS',
                  onTap: () {
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => TensePatternsScreen(
                          title: '${widget.course.title} Tense & Patterns',
                          patterns: tensePatterns,
                          appState: widget.appState,
                        ),
                      ),
                    );
                  },
                ),
                const SizedBox(height: 14),
              ],

              // 6. Hanzi Writing Course 3D Card (HSK 1–6B)
              if (showHanzi)
                _build3dCard(
                  isDark: isDark,
                  icon: Icons.brush_rounded,
                  title: 'Hanzi Writing Course',
                  subtitle: 'Stroke order, thick brush & color practice',
                  onTap: () {
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) =>
                            HanziWritingCourseScreen(appState: widget.appState),
                      ),
                    );
                  },
                ),

              if (pdfTask.isDownloading || audioTask.isDownloading)
                const Padding(
                  padding: EdgeInsets.only(top: 16),
                  child: Text(
                    'Downloads continue safely in the background even if you navigate back.',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

// ----------------------------------------------------------------------------
// নতুন স্ক্রিন ১: ৩০০টি রিয়েল-লাইফ মিনি ডায়ালগ রিডার (ক্যাটাগরি ফিল্টার + টগল + TTS)
// ----------------------------------------------------------------------------

class RealLifeDialoguesScreen extends StatefulWidget {
  final List dialogues;
  final AppState appState;

  const RealLifeDialoguesScreen({
    super.key,
    required this.dialogues,
    required this.appState,
  });

  @override
  State<RealLifeDialoguesScreen> createState() =>
      _RealLifeDialoguesScreenState();
}

class _RealLifeDialoguesScreenState extends State<RealLifeDialoguesScreen> {
  int _selectedCategoryId = 0; // 0 = All

  @override
  Widget build(BuildContext context) {
    final isDark = widget.appState.isDarkMode;
    final catMap = <int, String>{0: 'All (সব)'};
    for (final d in widget.dialogues) {
      final cid = (d['category_id'] as num?)?.toInt() ?? 0;
      final cname = (d['category_bn'] ?? d['category_zh'] ?? 'Category').toString();
      if (cid > 0) catMap[cid] = cname;
    }

    final filtered = _selectedCategoryId == 0
        ? widget.dialogues
        : widget.dialogues
            .where((d) => (d['category_id'] as num?)?.toInt() == _selectedCategoryId)
            .toList();

    return AnimatedBuilder(
      animation: widget.appState,
      builder: (context, _) {
        final showPinyin = widget.appState.dialogueShowPinyin;
        final showMeaning = widget.appState.dialogueShowMeaning;
        final showWords = widget.appState.dialogueShowWordByWord;

        return Scaffold(
          appBar: AppBar(
            title: Text('Real-Life Dialogues (${filtered.length})'),
            actions: [
              GlobalAudioToggleIcon(),
            ],
          ),
          body: Column(
            children: [
              // Layer Toggles
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                color: isDark ? kNightCard : const Color(0xFFFFF5EE),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      FilterChip(
                        label: const Text('Pinyin'),
                        selected: showPinyin,
                        onSelected: widget.appState.setDialogueShowPinyin,
                      ),
                      const SizedBox(width: 8),
                      FilterChip(
                        label: const Text('বাংলা অর্থ'),
                        selected: showMeaning,
                        onSelected: widget.appState.setDialogueShowMeaning,
                      ),
                      const SizedBox(width: 8),
                      FilterChip(
                        label: const Text('Word-by-Word'),
                        selected: showWords,
                        onSelected: widget.appState.setDialogueShowWordByWord,
                      ),
                    ],
                  ),
                ),
              ),
              // Category Chips
              if (catMap.length > 1)
                SizedBox(
                  height: 46,
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    children: catMap.entries.map((e) {
                      final active = _selectedCategoryId == e.key;
                      return Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: ChoiceChip(
                          label: Text(
                            e.key == 0 ? e.value : '${e.key}. ${e.value}',
                            style: TextStyle(
                              fontSize: 12,
                              color: active ? Colors.white : null,
                            ),
                          ),
                          selected: active,
                          selectedColor: kImperialRed,
                          onSelected: (_) =>
                              setState(() => _selectedCategoryId = e.key),
                        ),
                      );
                    }).toList(),
                  ),
                ),
              Expanded(
                child: filtered.isEmpty
                    ? const Center(
                        child: Text(
                          'No dialogues loaded.\nCheck assets/vocab/hsk2_real_life_dialogues.json',
                          textAlign: TextAlign.center,
                        ),
                      )
                    : ListView.builder(
                        padding: const EdgeInsets.all(12),
                        itemCount: filtered.length,
                        itemBuilder: (context, idx) {
                          final d = filtered[idx];
                          final id = d['id'] ?? idx + 1;
                          final titleZh = (d['title_zh'] ?? '').toString();
                          final titleBn = (d['title_bn'] ?? '').toString();
                          final lines = (d['lines'] as List<dynamic>? ?? []);

                          return Card(
                            margin: const EdgeInsets.only(bottom: 12),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: ExpansionTile(
                              title: Text(
                                '#$id  $titleZh',
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold),
                              ),
                              subtitle: Text(titleBn,
                                  style: const TextStyle(fontSize: 12.5)),
                              children: lines.map((rawLine) {
                                final line = rawLine as Map<String, dynamic>;
                                final speaker =
                                    (line['speaker'] ?? '').toString();
                                final hanzi = (line['hanzi'] ?? '').toString();
                                final pinyin =
                                    (line['pinyin'] ?? '').toString();
                                final bn = (line['bn'] ?? '').toString();
                                final words =
                                    (line['words'] as List<dynamic>? ?? []);

                                return Container(
                                  width: double.infinity,
                                  padding: const EdgeInsets.fromLTRB(
                                      14, 8, 10, 10),
                                  decoration: BoxDecoration(
                                    border: Border(
                                      top: BorderSide(
                                        color: isDark
                                            ? Colors.white12
                                            : Colors.black12,
                                      ),
                                    ),
                                  ),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Expanded(
                                            child: Text(
                                              '$speaker: $hanzi',
                                              style: const TextStyle(
                                                fontSize: 16.5,
                                                fontWeight: FontWeight.bold,
                                              ),
                                            ),
                                          ),
                                          IconButton(
                                            icon: const Icon(
                                                Icons.volume_up_rounded,
                                                color: kImperialRed,
                                                size: 20),
                                            onPressed: () => TtsService
                                                .instance
                                                .speak(hanzi),
                                          ),
                                        ],
                                      ),
                                      if (showPinyin && pinyin.isNotEmpty)
                                        Text(
                                          pinyin,
                                          style: TextStyle(
                                            fontSize: 13,
                                            color: isDark
                                                ? Colors.amber.shade200
                                                : kImperialRed,
                                          ),
                                        ),
                                      if (showMeaning && bn.isNotEmpty)
                                        Padding(
                                          padding:
                                              const EdgeInsets.only(top: 3),
                                          child: Text(bn,
                                              style: const TextStyle(
                                                  fontSize: 13.5)),
                                        ),
                                      if (showWords && words.isNotEmpty)
                                        Padding(
                                          padding:
                                              const EdgeInsets.only(top: 6),
                                          child: Wrap(
                                            spacing: 6,
                                            runSpacing: 4,
                                            children: words.map((rw) {
                                              final w =
                                                  rw as Map<String, dynamic>;
                                              return Chip(
                                                visualDensity:
                                                    VisualDensity.compact,
                                                label: Text(
                                                  '${w['h'] ?? ''} (${w['p'] ?? ''}): ${w['bn'] ?? ''}',
                                                  style: const TextStyle(
                                                      fontSize: 11.2),
                                                ),
                                              );
                                            }).toList(),
                                          ),
                                        ),
                                    ],
                                  ),
                                );
                              }).toList(),
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        );
      },
    );
  }
}

// ----------------------------------------------------------------------------
// নতুন স্ক্রিন ২: ১০০টি লিসেনিং প্যারাগ্রাফ রিডার (Hide/Show + TTS)
// ----------------------------------------------------------------------------

class ListeningParagraphsScreen extends StatefulWidget {
  final List paragraphs;
  final AppState appState;

  const ListeningParagraphsScreen({
    super.key,
    required this.paragraphs,
    required this.appState,
  });

  @override
  State<ListeningParagraphsScreen> createState() =>
      _ListeningParagraphsScreenState();
}

class _ListeningParagraphsScreenState extends State<ListeningParagraphsScreen> {
  bool _showHanzi = true;
  bool _showPinyin = true;
  bool _showMeaning = true;
  bool _showWords = true;

  @override
  Widget build(BuildContext context) {
    final isDark = widget.appState.isDarkMode;

    return Scaffold(
      appBar: AppBar(
        title: Text('Listening Paragraphs (${widget.paragraphs.length})'),
        actions: [
          GlobalAudioToggleIcon(),
        ],
      ),
      body: Column(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            color: isDark ? kNightCard : const Color(0xFFFFF5EE),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  FilterChip(
                    label: const Text('Hanzi'),
                    selected: _showHanzi,
                    onSelected: (v) => setState(() => _showHanzi = v),
                  ),
                  const SizedBox(width: 8),
                  FilterChip(
                    label: const Text('Pinyin'),
                    selected: _showPinyin,
                    onSelected: (v) => setState(() => _showPinyin = v),
                  ),
                  const SizedBox(width: 8),
                  FilterChip(
                    label: const Text('বাংলা অর্থ'),
                    selected: _showMeaning,
                    onSelected: (v) => setState(() => _showMeaning = v),
                  ),
                  const SizedBox(width: 8),
                  FilterChip(
                    label: const Text('Word-by-Word'),
                    selected: _showWords,
                    onSelected: (v) => setState(() => _showWords = v),
                  ),
                ],
              ),
            ),
          ),
          Expanded(
            child: widget.paragraphs.isEmpty
                ? const Center(
                    child: Text(
                      'No paragraphs loaded.\nCheck assets/vocab/hsk2_listening_paragraphs.json',
                      textAlign: TextAlign.center,
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.all(12),
                    itemCount: widget.paragraphs.length,
                    itemBuilder: (context, idx) {
                      final p = widget.paragraphs[idx];
                      final id = p['id'] ?? idx + 1;
                      final titleZh =
                          (p['title_zh'] ?? p['title'] ?? '').toString();
                      final titleBn = (p['title_bn'] ?? '').toString();
                      final lines = (p['lines'] as List<dynamic>? ??
                          p['sentences'] as List<dynamic>? ??
                          []);
                      final fullText = lines
                          .map((l) => (l as Map)['hanzi'] ?? '')
                          .join(' ');

                      return Card(
                        margin: const EdgeInsets.only(bottom: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: ExpansionTile(
                          title: Text(
                            '#$id  $titleZh',
                            style: const TextStyle(fontWeight: FontWeight.bold),
                          ),
                          subtitle: titleBn.isNotEmpty
                              ? Text(titleBn,
                                  style: const TextStyle(fontSize: 12.5))
                              : null,
                          trailing: IconButton(
                            tooltip: 'Listen Full Paragraph',
                            icon: const Icon(Icons.play_circle_fill_rounded,
                                color: kImperialRed, size: 30),
                            onPressed: () {
                              if (fullText.trim().isNotEmpty) {
                                TtsService.instance.speak(fullText);
                              }
                            },
                          ),
                          children: lines.map((rawLine) {
                            final line = rawLine as Map<String, dynamic>;
                            final hanzi = (line['hanzi'] ?? '').toString();
                            final pinyin = (line['pinyin'] ?? '').toString();
                            final bn = (line['bn'] ?? '').toString();
                            final words =
                                (line['words'] as List<dynamic>? ?? []);

                            return Container(
                              width: double.infinity,
                              padding:
                                  const EdgeInsets.fromLTRB(14, 8, 10, 10),
                              decoration: BoxDecoration(
                                border: Border(
                                  top: BorderSide(
                                    color: isDark
                                        ? Colors.white12
                                        : Colors.black12,
                                  ),
                                ),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          _showHanzi
                                              ? hanzi
                                              : '••••• (Hidden for listening)',
                                          style: TextStyle(
                                            fontSize: _showHanzi ? 16 : 13,
                                            fontWeight: _showHanzi
                                                ? FontWeight.bold
                                                : FontWeight.normal,
                                            color: _showHanzi
                                                ? null
                                                : Colors.grey,
                                          ),
                                        ),
                                      ),
                                      IconButton(
                                        icon: const Icon(
                                            Icons.volume_up_rounded,
                                            color: kImperialRed,
                                            size: 20),
                                        onPressed: () =>
                                            TtsService.instance.speak(hanzi),
                                      ),
                                    ],
                                  ),
                                  if (_showPinyin && pinyin.isNotEmpty)
                                    Text(
                                      pinyin,
                                      style: TextStyle(
                                        fontSize: 13,
                                        color: isDark
                                            ? Colors.amber.shade200
                                            : kImperialRed,
                                      ),
                                    ),
                                  if (_showMeaning && bn.isNotEmpty)
                                    Padding(
                                      padding: const EdgeInsets.only(top: 3),
                                      child: Text(bn,
                                          style:
                                              const TextStyle(fontSize: 13.5)),
                                    ),
                                  if (_showWords && words.isNotEmpty)
                                    Padding(
                                      padding: const EdgeInsets.only(top: 6),
                                      child: Wrap(
                                        spacing: 6,
                                        runSpacing: 4,
                                        children: words.map((rw) {
                                          final w = rw as Map<String, dynamic>;
                                          return Chip(
                                            visualDensity:
                                                VisualDensity.compact,
                                            label: Text(
                                              '${w['h'] ?? ''} (${w['p'] ?? ''}): ${w['bn'] ?? ''}',
                                              style: const TextStyle(
                                                  fontSize: 11.2),
                                            ),
                                          );
                                        }).toList(),
                                      ),
                                    ),
                                ],
                              ),
                            );
                          }).toList(),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

// ============================================================================
// 12A. DEDICATED VERBS LIST SCREEN (HSK 1–6B)
// ============================================================================

class VerbListScreen extends StatefulWidget {
  final String title;
  final List<VocabWord> verbs;
  final AppState appState;

  const VerbListScreen({
    super.key,
    required this.title,
    required this.verbs,
    required this.appState,
  });

  @override
  State<VerbListScreen> createState() => _VerbListScreenState();
}

class _VerbListScreenState extends State<VerbListScreen> {
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = widget.appState.isDarkMode;
    final filtered = _query.trim().isEmpty
        ? widget.verbs
        : VocabRepository.instance.search(_query, pool: widget.verbs);

    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 6),
            child: TextField(
              controller: _searchCtrl,
              onChanged: (v) => setState(() => _query = v),
              decoration: InputDecoration(
                hintText: 'Search verbs (Hanzi, Pinyin, বাংলা, English)...',
                prefixIcon: const Icon(Icons.search_rounded),
                suffixIcon: _query.isNotEmpty
                    ? IconButton(
                        icon: const Icon(Icons.clear_rounded),
                        onPressed: () {
                          _searchCtrl.clear();
                          setState(() => _query = '');
                        },
                      )
                    : null,
                filled: true,
                fillColor: isDark ? kNightCard : const Color(0xFFF6F1E7),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                  borderSide: BorderSide.none,
                ),
                contentPadding: const EdgeInsets.symmetric(vertical: 0),
              ),
            ),
          ),
          Expanded(
            child: filtered.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        widget.verbs.isEmpty
                            ? 'এই লেভেলের JSON ফাইলে এখনো আলাদা করে কোনো Verb ট্যাগ (posType: "verb") দেওয়া হয়নি।'
                            : 'কোনো Verb পাওয়া যায়নি।',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 14,
                          color: isDark ? Colors.white70 : Colors.black54,
                        ),
                      ),
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.fromLTRB(14, 6, 14, 24),
                    itemCount: filtered.length,
                    itemBuilder: (_, idx) {
                      final w = filtered[idx];
                      return Card(
                        margin: const EdgeInsets.only(bottom: 10),
                        color: isDark ? kNightCard : Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                          side: BorderSide(
                            color: kImperialRed.withValues(alpha: 0.25),
                          ),
                        ),
                        child: ListTile(
                          onTap: () => TtsService.instance.speak(w.hanzi),
                          leading: Container(
                            width: 34,
                            height: 34,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: kImperialRed.withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(9),
                            ),
                            child: Text(
                              '${idx + 1}',
                              style: const TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 12.5,
                                color: kImperialRed,
                              ),
                            ),
                          ),
                          title: Wrap(
                            spacing: 8,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                w.hanzi,
                                style: const TextStyle(
                                  fontSize: 19,
                                  fontWeight: FontWeight.bold,
                                  color: Color(0xFFB71C1C),
                                ),
                              ),
                              Text(
                                w.pinyin,
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: isDark
                                      ? Colors.white70
                                      : Colors.black87,
                                ),
                              ),
                            ],
                          ),
                          subtitle: Padding(
                            padding: const EdgeInsets.only(top: 3),
                            child: Text(
                              w.en.isNotEmpty ? '${w.bn} • ${w.en}' : w.bn,
                              style: TextStyle(
                                fontSize: 13,
                                color: isDark
                                    ? Colors.white70
                                    : Colors.black87,
                              ),
                            ),
                          ),
                          trailing: IconButton(
                            icon: const Icon(Icons.volume_up_rounded,
                                color: kImperialRed),
                            onPressed: () => TtsService.instance.speak(w.hanzi),
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

// ============================================================================
// 12B. COURSE AUDIO LESSONS FOLDER SCREEN (WITH LEVEL FAVORITES BAR)
// ============================================================================

class CourseAudioFolderScreen extends StatelessWidget {
  final HskCourseItem course;
  final List<String> lessonNames;
  final Map<String, List<File>> lessonTracks;
  final AppState appState;

  const CourseAudioFolderScreen({
    super.key,
    required this.course,
    required this.lessonNames,
    required this.lessonTracks,
    required this.appState,
  });

  List<File> _collectFavoriteFiles() {
    final favPaths = appState.getFavoriteTrackPaths(course.id);
    if (favPaths.isEmpty) return [];
    final matched = <File>[];
    for (final lesson in lessonNames) {
      for (final f in lessonTracks[lesson] ?? const <File>[]) {
        if (favPaths.contains(f.path)) {
          matched.add(f);
        }
      }
    }
    return matched;
  }

  void _openFavoritesPlaylist(BuildContext context, List<File> favFiles) {
    const favLessonKey = '❤️ Favorites';
    final mergedNames = [favLessonKey, ...lessonNames];
    final mergedTracks = <String, List<File>>{
      favLessonKey: favFiles,
      ...lessonTracks,
    };

    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => LessonAudioPlayerScreen(
          courseId: course.id,
          courseTitle: course.title,
          allLessonNames: mergedNames,
          allLessonTracks: mergedTracks,
          initialLessonIndex: 0,
          appState: appState,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: appState,
      builder: (context, _) {
        final favFiles = _collectFavoriteFiles();
        final isDark = appState.isDarkMode;

        return Scaffold(
          appBar: AppBar(title: Text('${course.title} • Audio Lessons')),
          body: Column(
            children: [
              // Level-based ❤️ Favorites Playlist Bar at Top
              Container(
                width: double.infinity,
                margin: const EdgeInsets.fromLTRB(14, 12, 14, 4),
                decoration: BoxDecoration(
                  gradient: isDark
                      ? null
                      : const LinearGradient(
                          colors: [Color(0xFFFFF5F5), Color(0xFFFFE5E5)],
                        ),
                  color: isDark ? const Color(0xFF2B1919) : null,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: kImperialRed.withValues(alpha: 0.45),
                    width: 1.3,
                  ),
                ),
                child: ListTile(
                  leading: const CircleAvatar(
                    backgroundColor: kImperialRed,
                    foregroundColor: Colors.white,
                    child: Icon(Icons.favorite_rounded, size: 20),
                  ),
                  title: Text(
                    '❤️ Favorites (${course.title})',
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      color: kImperialRed,
                    ),
                  ),
                  subtitle: Text(
                    favFiles.isEmpty
                        ? 'Tap ❤️ inside any lesson to add tracks here'
                        : '${favFiles.length} Favorite Tracks • Tap to play with full controls',
                    style: const TextStyle(fontSize: 12),
                  ),
                  trailing: favFiles.isNotEmpty
                      ? FilledButton.icon(
                          style: FilledButton.styleFrom(
                            backgroundColor: kImperialRed,
                          ),
                          onPressed: () =>
                              _openFavoritesPlaylist(context, favFiles),
                          icon: const Icon(Icons.play_arrow_rounded, size: 18),
                          label: const Text('Play'),
                        )
                      : null,
                  onTap: favFiles.isNotEmpty
                      ? () => _openFavoritesPlaylist(context, favFiles)
                      : null,
                ),
              ),
              Expanded(
                child: ListView.builder(
                  padding: const EdgeInsets.all(14),
                  itemCount: lessonNames.length,
                  itemBuilder: (context, idx) {
                    final lessonTitle = lessonNames[idx];
                    final count = lessonTracks[lessonTitle]?.length ?? 0;
                    return Card(
                      margin: const EdgeInsets.only(bottom: 10),
                      child: ListTile(
                        leading: CircleAvatar(
                          backgroundColor: kImperialRed,
                          foregroundColor: Colors.white,
                          child: Text('${idx + 1}'),
                        ),
                        title: Text(
                          '${course.title} • $lessonTitle',
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                        subtitle: Text('$count Tracks'),
                        trailing: const Icon(Icons.play_arrow_rounded),
                        onTap: () {
                          final favs = _collectFavoriteFiles();
                          if (favs.isNotEmpty) {
                            const favLessonKey = '❤️ Favorites';
                            final mergedNames = [favLessonKey, ...lessonNames];
                            final mergedTracks = <String, List<File>>{
                              favLessonKey: favs,
                              ...lessonTracks,
                            };
                            Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (_) => LessonAudioPlayerScreen(
                                  courseId: course.id,
                                  courseTitle: course.title,
                                  allLessonNames: mergedNames,
                                  allLessonTracks: mergedTracks,
                                  initialLessonIndex: idx + 1,
                                  appState: appState,
                                ),
                              ),
                            );
                          } else {
                            Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (_) => LessonAudioPlayerScreen(
                                  courseId: course.id,
                                  courseTitle: course.title,
                                  allLessonNames: lessonNames,
                                  allLessonTracks: lessonTracks,
                                  initialLessonIndex: idx,
                                  appState: appState,
                                ),
                              ),
                            );
                          }
                        },
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

// ============================================================================
// 12C. TENSE & GRAMMAR PATTERNS SCREEN (HSK 1–4B)
// ============================================================================

class TensePatternsScreen extends StatelessWidget {
  final String title;
  final List<TensePatternItem> patterns;
  final AppState appState;

  const TensePatternsScreen({
    super.key,
    required this.title,
    required this.patterns,
    required this.appState,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = appState.isDarkMode;

    return Scaffold(
      appBar: AppBar(
        title: Text(title),
        actions: const [GlobalAudioToggleIcon()],
      ),
      body: ListView.builder(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 24),
        itemCount: patterns.length,
        itemBuilder: (context, idx) {
          final item = patterns[idx];
          return Container(
            margin: const EdgeInsets.only(bottom: 14),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: isDark ? kNightCard : Colors.white,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                color: isDark
                    ? Colors.white12
                    : kImperialRed.withValues(alpha: 0.30),
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.05),
                  blurRadius: 6,
                  offset: const Offset(0, 3),
                ),
              ],
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: kImperialRed,
                        borderRadius: BorderRadius.circular(7),
                      ),
                      child: Text(
                        '${idx + 1}',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        item.title,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.bold,
                          color:
                              isDark ? const Color(0xFFEF5350) : kImperialRed,
                        ),
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(
                        color: kImperialGold.withValues(alpha: 0.22),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        item.category,
                        style: const TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: isDark ? Colors.black26 : const Color(0xFFFDF8EE),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: kImperialGold.withValues(alpha: 0.55),
                    ),
                  ),
                  child: Text(
                    'ফর্মুলা: ${item.pattern}',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.bold,
                      color: isDark
                          ? Colors.amber.shade200
                          : const Color(0xFF5D090E),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  item.explanationBn,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.45,
                    color: isDark ? Colors.white70 : Colors.black87,
                  ),
                ),
                const SizedBox(height: 10),
                ...item.examples.map(
                  (ex) => Container(
                    margin: const EdgeInsets.only(bottom: 7),
                    child: Material(
                      color: isDark
                          ? const Color(0xFF242424)
                          : const Color(0xFFFAF7F2),
                      borderRadius: BorderRadius.circular(11),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(11),
                        onTap: () => TtsService.instance.speak(ex.hanzi),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 11, vertical: 8),
                          child: Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      ex.hanzi,
                                      style: const TextStyle(
                                        fontSize: 17,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      '${ex.pinyin} (${ex.pron})',
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w600,
                                        color: isDark
                                            ? const Color(0xFFEF5350)
                                            : kImperialRed,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      ex.en.isNotEmpty
                                          ? '${ex.bn} — ${ex.en}'
                                          : ex.bn,
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        fontWeight: FontWeight.w600,
                                        color: isDark
                                            ? Colors.white70
                                            : Colors.black87,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const Icon(
                                Icons.volume_up_rounded,
                                size: 20,
                                color: kImperialRed,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

// ============================================================================
// 13. PDF READER (VERTICAL SCALE THUMB + EDGE TAP + QUICK DIALOGUE HELPER)
// ============================================================================

class FastPdfReaderScreen extends StatefulWidget {
  final String courseId;
  final String title;
  final String filePath;
  final List<String> lessonNames;
  final Map<String, List<File>> lessonTracks;
  final AppState appState;

  const FastPdfReaderScreen({
    super.key,
    required this.courseId,
    required this.title,
    required this.filePath,
    required this.appState,
    this.lessonNames = const [],
    this.lessonTracks = const {},
  });

  @override
  State<FastPdfReaderScreen> createState() => _FastPdfReaderScreenState();
}

class _FastPdfReaderScreenState extends State<FastPdfReaderScreen> {
  final PdfViewerController _pdfController = PdfViewerController();
  final GlobalAudioService _audio = GlobalAudioService.instance;

  int _currentPage = 1;
  int _totalPages = 0;
  int _initialPage = 1;
  bool _ready = false;

  bool _isDraggingThumb = false;
  double _dragFraction = 0.0;

  // ফুল-স্ক্রিন টগলের জন্য (পিডিএফ-এ ট্যাপ করলে AppBar ও Audio Bar লুকাবে/ফিরবে)
  bool _isFullScreen = false;
  bool _audioWasVisibleBeforeFullScreen = false;

  // Quick Helper পপ-আপের শেষ সিলেক্ট করা চ্যাপ্টার ও টেক্সট মনে রাখার জন্য
  int _lastHelperChapterIdx = 0;
  int _lastHelperLessonIdx = 0;

  bool get _hasAudio => widget.lessonNames.isNotEmpty;

  @override
  void initState() {
    super.initState();
    _initPdf();
    _initUnifiedAudio();
  }

  @override
  void dispose() {
    if (_isFullScreen &&
        _audioWasVisibleBeforeFullScreen &&
        _audio.isMiniPlayerDismissed) {
      _audio.toggleGlobalMiniPlayerVisibility();
    }
    super.dispose();
  }

  void _toggleFullScreen() {
    final nextFullScreen = !_isFullScreen;
    if (nextFullScreen) {
      _audioWasVisibleBeforeFullScreen = !_audio.isMiniPlayerDismissed;
      if (_audio.hasLoadedLesson && !_audio.isMiniPlayerDismissed) {
        _audio.toggleGlobalMiniPlayerVisibility();
      }
    } else {
      if (_audioWasVisibleBeforeFullScreen &&
          _audio.hasLoadedLesson &&
          _audio.isMiniPlayerDismissed) {
        _audio.toggleGlobalMiniPlayerVisibility();
      }
    }
    setState(() => _isFullScreen = nextFullScreen);
  }

  List<DialogueChapter> _getMatchingDialogues() {
    final repo = VocabRepository.instance;
    final normId = widget.courseId
        .toLowerCase()
        .replaceAll('—', '')
        .replaceAll('-', '')
        .replaceAll('_', '')
        .replaceAll('part', '')
        .replaceAll(' ', '');
    final normTitle = widget.title
        .toLowerCase()
        .replaceAll('—', '')
        .replaceAll('-', '')
        .replaceAll('_', '')
        .replaceAll('part', '')
        .replaceAll(' ', '');

    if (normId.contains('hsk1') && !normId.contains('10')) {
      return repo.hsk1DialogueChapters;
    }
    if (normId.contains('hsk2')) return repo.hsk2DialogueChapters;
    if (normId.contains('hsk3')) return repo.hsk3DialogueChapters;
    if (normId.contains('4a') || normTitle.contains('4a')) {
      return repo.hsk4aDialogueChapters;
    }
    if (normId.contains('4b') || normTitle.contains('4b')) {
      return repo.hsk4bDialogueChapters;
    }
    return const [];
  }

  void _openQuickDialogueHelper(List<DialogueChapter> chapters) {
    if (chapters.isEmpty) return;
    int chIdx = _lastHelperChapterIdx.clamp(0, chapters.length - 1);
    int lsIdx = _lastHelperLessonIdx.clamp(
      0,
      chapters[chIdx].lessons.isEmpty ? 0 : chapters[chIdx].lessons.length - 1,
    );

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        return DraggableScrollableSheet(
          initialChildSize: 0.55, // শুরুতে ৫৫% উচ্চতায় খুলবে
          minChildSize: 0.28, // টেনে ২৮% পর্যন্ত ছোট করা যাবে
          maxChildSize: 0.88, // টেনে ৮৮% পর্যন্ত বড় করা যাবে
          expand: false,
          builder: (ctx, scrollController) {
            return StatefulBuilder(
              builder: (ctx, setSheetState) {
                final isDark = widget.appState.isDarkMode;
                final chapter = chapters[chIdx];
                final lessons = chapter.lessons;
                final safeLsIdx =
                    lessons.isEmpty ? 0 : lsIdx.clamp(0, lessons.length - 1);
                final currentLesson =
                    lessons.isEmpty ? null : lessons[safeLsIdx];

                return Container(
                  decoration: BoxDecoration(
                    color: isDark ? kNightCard : const Color(0xFFFFFBF2),
                    borderRadius:
                        const BorderRadius.vertical(top: Radius.circular(22)),
                    border: Border.all(
                      color: kImperialGold.withValues(alpha: 0.7),
                      width: 1.4,
                    ),
                  ),
                  child: Column(
                    children: [
                      // Drag Handle
                      Center(
                        child: Container(
                          width: 46,
                          height: 5,
                          margin: const EdgeInsets.only(top: 10, bottom: 8),
                          decoration: BoxDecoration(
                            color: Colors.grey.withValues(alpha: 0.5),
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ),
                      ),
                      // Header
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                        child: Row(
                          children: [
                            const Icon(Icons.forum_rounded,
                                color: kImperialRed, size: 20),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                '${widget.title} • Quick Helper',
                                style: TextStyle(
                                  fontSize: 15.5,
                                  fontWeight: FontWeight.bold,
                                  color: isDark
                                      ? Colors.white
                                      : const Color(0xFF4A070B),
                                ),
                              ),
                            ),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              icon: const Icon(Icons.close_rounded),
                              onPressed: () => Navigator.pop(ctx),
                            ),
                          ],
                        ),
                      ),
                      const Divider(height: 8),
                      // Manual Chapter Dropdown + Text 1/2/3/4 Chips
                      Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 6),
                        child: Row(
                          children: [
                            Container(
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 10),
                              decoration: BoxDecoration(
                                color: isDark ? Colors.black26 : Colors.white,
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(
                                  color: kImperialRed.withValues(alpha: 0.4),
                                ),
                              ),
                              child: DropdownButtonHideUnderline(
                                child: DropdownButton<int>(
                                  value: chIdx,
                                  isDense: true,
                                  items: List.generate(
                                    chapters.length,
                                    (i) => DropdownMenuItem(
                                      value: i,
                                      child: Text(
                                        'অধ্যায় ${chapters[i].chapter}',
                                        style: const TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                    ),
                                  ),
                                  onChanged: (val) {
                                    if (val == null) return;
                                    setSheetState(() {
                                      chIdx = val;
                                      lsIdx = 0;
                                      _lastHelperChapterIdx = chIdx;
                                      _lastHelperLessonIdx = 0;
                                    });
                                  },
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: SingleChildScrollView(
                                scrollDirection: Axis.horizontal,
                                child: Row(
                                  children:
                                      List.generate(lessons.length, (i) {
                                    final selected = i == safeLsIdx;
                                    return Padding(
                                      padding: const EdgeInsets.only(right: 6),
                                      child: ChoiceChip(
                                        label: Text(
                                          'Text ${i + 1}',
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.bold,
                                            color:
                                                selected ? Colors.white : null,
                                          ),
                                        ),
                                        selected: selected,
                                        selectedColor: kImperialRed,
                                        visualDensity: VisualDensity.compact,
                                        onSelected: (_) {
                                          setSheetState(() {
                                            lsIdx = i;
                                            _lastHelperLessonIdx = i;
                                          });
                                        },
                                      ),
                                    );
                                  }),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const Divider(height: 6),
                      // Body: শুধুমাত্র বাংলা অর্থ ও শব্দে শব্দে (Scroll + Drag যুক্ত)
                      Expanded(
                        child: currentLesson == null
                            ? const Center(child: Text('No dialogues found.'))
                            : ListView.builder(
                                controller: scrollController,
                                padding:
                                    const EdgeInsets.fromLTRB(12, 8, 12, 16),
                                itemCount: currentLesson.dialogues.length,
                                itemBuilder: (_, idx) {
                                  final d = currentLesson.dialogues[idx];
                                  return Container(
                                    margin: const EdgeInsets.only(bottom: 10),
                                    padding: const EdgeInsets.all(12),
                                    decoration: BoxDecoration(
                                      color: isDark
                                          ? const Color(0xFF242424)
                                          : Colors.white,
                                      borderRadius: BorderRadius.circular(14),
                                      border: Border.all(
                                        color: isDark
                                            ? Colors.white12
                                            : kImperialRed
                                                .withValues(alpha: 0.2),
                                      ),
                                    ),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Row(
                                          children: [
                                            Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                      horizontal: 8,
                                                      vertical: 2),
                                              decoration: BoxDecoration(
                                                color: (d.speaker == 'A' ||
                                                        d.speaker == '小丽' ||
                                                        d.speaker == '周太太')
                                                    ? kImperialRed
                                                    : const Color(0xFF2E7D32),
                                                borderRadius:
                                                    BorderRadius.circular(8),
                                              ),
                                              child: Text(
                                                d.speaker,
                                                style: const TextStyle(
                                                  fontSize: 11.5,
                                                  fontWeight: FontWeight.bold,
                                                  color: Colors.white,
                                                ),
                                              ),
                                            ),
                                            const SizedBox(width: 8),
                                            const Text(
                                              'বাংলা অর্থ:',
                                              style: TextStyle(
                                                fontSize: 11.5,
                                                fontWeight: FontWeight.bold,
                                                color: Colors.grey,
                                              ),
                                            ),
                                          ],
                                        ),
                                        const SizedBox(height: 6),
                                        Text(
                                          d.bn,
                                          style: TextStyle(
                                            fontSize: 15,
                                            fontWeight: FontWeight.bold,
                                            color: isDark
                                                ? Colors.white
                                                : Colors.black87,
                                          ),
                                        ),
                                        if (d.wordByWord.isNotEmpty) ...[
                                          const SizedBox(height: 8),
                                          Container(
                                            width: double.infinity,
                                            padding: const EdgeInsets.symmetric(
                                                horizontal: 10, vertical: 7),
                                            decoration: BoxDecoration(
                                              color: isDark
                                                  ? Colors.black26
                                                  : const Color(0xFFFDF8EE),
                                              borderRadius:
                                                  BorderRadius.circular(10),
                                              border: Border.all(
                                                color: kImperialGold
                                                    .withValues(alpha: 0.45),
                                              ),
                                            ),
                                            child: Text(
                                              'শব্দে শব্দে: ${d.wordByWord}',
                                              style: TextStyle(
                                                fontSize: 12.5,
                                                height: 1.35,
                                                color: isDark
                                                    ? Colors.white70
                                                    : Colors.black87,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                  );
                                },
                              ),
                      ),
                    ],
                  ),
                );
              },
            );
          },
        );
      },
    );
  }

  Future<void> _initPdf() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getInt('pdf_page_${widget.courseId}') ?? 1;
    if (!mounted) return;
    setState(() {
      _initialPage = saved < 1 ? 1 : saved;
      _currentPage = _initialPage;
      _ready = true;
    });
  }

  void _initUnifiedAudio() {
    if (!_hasAudio) return;
    if (_audio.courseId != widget.courseId || !_audio.hasLoadedLesson) {
      _audio.loadLessonAndPlay(
        courseId: widget.courseId,
        courseTitle: widget.title,
        allLessonNames: widget.lessonNames,
        allLessonTracks: widget.lessonTracks,
        lessonIndex: 0,
        autoPlay: false,
      );
    }
  }

  Future<void> _savePage(int page) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('pdf_page_${widget.courseId}', page);
    widget.appState.updateLastStudied(
      courseId: widget.courseId,
      label: '${widget.title} • Page $page',
      type: 'pdf',
    );
  }

  String _normalizeDigits(String raw) {
    const bnDigits = ['০', '১', '২', '৩', '৪', '৫', '৬', '৭', '৮', '৯'];
    var out = raw.trim();
    for (int i = 0; i < 10; i++) {
      out = out.replaceAll(bnDigits[i], '$i');
    }
    return out;
  }

  Future<void> _jumpToTargetPage(int targetPage) async {
    if (_totalPages <= 0) return;
    final clamped = targetPage.clamp(1, _totalPages);
    setState(() {
      _currentPage = clamped;
    });
    if (_pdfController.isReady) {
      await _pdfController.goToPage(
        pageNumber: clamped,
        anchor: PdfPageAnchor.top,
        duration: Duration.zero,
      );
    }
    await _savePage(clamped);
  }

  void _goPreviousPage() {
    if (_currentPage > 1) {
      _jumpToTargetPage(_currentPage - 1);
    }
  }

  void _goNextPage() {
    if (_totalPages > 0 && _currentPage < _totalPages) {
      _jumpToTargetPage(_currentPage + 1);
    }
  }

  void _showJumpDialog() {
    if (_totalPages <= 0) return;
    final ctrl = TextEditingController();

    void submitJump(BuildContext dialogCtx) {
      final normalized = _normalizeDigits(ctrl.text);
      final parsed = int.tryParse(normalized);
      Navigator.pop(dialogCtx);
      if (parsed != null && parsed >= 1 && parsed <= _totalPages) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            _jumpToTargetPage(parsed);
          }
        });
      }
    }

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text(
          'Jump to Page',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: kImperialRed.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                'Total Pages: $_totalPages  •  Current: $_currentPage',
                style: const TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 13,
                  color: kImperialRed,
                ),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: ctrl,
              autofocus: true,
              keyboardType: TextInputType.number,
              textInputAction: TextInputAction.go,
              onSubmitted: (_) => submitJump(ctx),
              decoration: InputDecoration(
                labelText: 'Enter page number (1 – $_totalPages)',
                hintText: 'e.g. 55',
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: kImperialRed),
            onPressed: () => submitJump(ctx),
            child: const Text('Go'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = widget.appState.isDarkMode;
    final helperDialogues = _getMatchingDialogues();
    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;

    return Scaffold(
      // ফুল-স্ক্রিন মোডে AppBar লুকানো থাকবে, আর Landscape-এ স্লিম (40px) হবে
      appBar: _isFullScreen
          ? null
          : AppBar(
              toolbarHeight: isLandscape ? 40 : null,
              title: Text(
                widget.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: isLandscape ? const TextStyle(fontSize: 16) : null,
              ),
              actions: [
                if (helperDialogues.isNotEmpty)
                  IconButton(
                    tooltip: 'Quick Dialogue Helper (বাংলা + শব্দে শব্দে)',
                    icon: const Icon(Icons.forum_rounded),
                    onPressed: () =>
                        _openQuickDialogueHelper(helperDialogues),
                  ),
                const GlobalAudioToggleIcon(),
              ],
            ),
      body: !_ready
          ? const Center(child: CircularProgressIndicator())
          : LayoutBuilder(
              builder: (context, constraints) {
                const double thumbHeight = 62.0;
                const double thumbWidth = 34.0;
                const double verticalMargin = 10.0;
                final double usableTrack = (constraints.maxHeight -
                        thumbHeight -
                        verticalMargin * 2)
                    .clamp(1.0, double.infinity);

                final double pageFraction = _totalPages > 1
                    ? ((_currentPage - 1) / (_totalPages - 1)).clamp(0.0, 1.0)
                    : 0.0;

                final double activeFraction =
                    _isDraggingThumb ? _dragFraction : pageFraction;

                final double thumbTop =
                    verticalMargin + activeFraction * usableTrack;

                return Stack(
                  children: [
                    // PDF-এর মাঝখানে হালকা ট্যাপ করলে Full-Screen টগল হবে
                    GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      onTap: _toggleFullScreen,
                      child: Container(
                        color: isDark ? kNightDark : Colors.white,
                        child: PdfViewer.file(
                          widget.filePath,
                          controller: _pdfController,
                          initialPageNumber: _initialPage,
                          params: PdfViewerParams(
                            backgroundColor: isDark ? kNightDark : Colors.white,
                            pageDropShadow: null,
                            maxScale: 5.0,
                            minScale: 1.0,
                            onViewerReady: (document, controller) {
                              if (!mounted) return;
                              final safe = _initialPage.clamp(
                                1,
                                document.pages.length,
                              );
                              setState(() {
                                _totalPages = document.pages.length;
                                _currentPage = safe;
                              });
                              if (safe > 1) {
                                controller.goToPage(
                                  pageNumber: safe,
                                  duration: Duration.zero,
                                );
                              }
                              _savePage(safe);
                            },
                            onPageChanged: (page) {
                              if (page != null &&
                                  page != _currentPage &&
                                  !_isDraggingThumb) {
                                setState(() => _currentPage = page);
                                _savePage(page);
                              }
                            },
                          ),
                        ),
                      ),
                    ),

                    // LEFT EDGE TAP ZONE -> PREVIOUS PAGE
                    if (_totalPages > 1)
                      Positioned(
                        left: 0,
                        top: 0,
                        bottom: 0,
                        width: 46,
                        child: GestureDetector(
                          behavior: HitTestBehavior.translucent,
                          onTap: _goPreviousPage,
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: _currentPage > 1
                                ? Container(
                                    width: 22,
                                    height: 44,
                                    decoration: BoxDecoration(
                                      color:
                                          Colors.black.withValues(alpha: 0.14),
                                      borderRadius: const BorderRadius.only(
                                        topRight: Radius.circular(12),
                                        bottomRight: Radius.circular(12),
                                      ),
                                    ),
                                    child: const Icon(
                                      Icons.chevron_left_rounded,
                                      size: 18,
                                      color: Colors.white70,
                                    ),
                                  )
                                : const SizedBox.shrink(),
                          ),
                        ),
                      ),

                    // RIGHT EDGE TAP ZONE -> NEXT PAGE
                    if (_totalPages > 1)
                      Positioned(
                        right: 0,
                        top: 0,
                        bottom: 0,
                        width: 46,
                        child: GestureDetector(
                          behavior: HitTestBehavior.translucent,
                          onTap: _goNextPage,
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: _currentPage < _totalPages
                                ? Container(
                                    width: 22,
                                    height: 44,
                                    decoration: BoxDecoration(
                                      color:
                                          Colors.black.withValues(alpha: 0.14),
                                      borderRadius: const BorderRadius.only(
                                        topLeft: Radius.circular(12),
                                        bottomLeft: Radius.circular(12),
                                      ),
                                    ),
                                    child: const Icon(
                                      Icons.chevron_right_rounded,
                                      size: 18,
                                      color: Colors.white70,
                                    ),
                                  )
                                : const SizedBox.shrink(),
                          ),
                        ),
                      ),

                    // RIGHT VERTICAL SCROLL SCALE THUMB
                    if (_totalPages > 0)
                      Positioned(
                        right: 0,
                        top: thumbTop,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: _showJumpDialog,
                          onVerticalDragStart: (details) {
                            setState(() {
                              _isDraggingThumb = true;
                              _dragFraction = pageFraction;
                            });
                          },
                          onVerticalDragUpdate: (details) {
                            if (_totalPages <= 1) return;
                            final nextFrac = (_dragFraction +
                                    details.delta.dy / usableTrack)
                                .clamp(0.0, 1.0);
                            final target =
                                1 + (nextFrac * (_totalPages - 1)).round();
                            setState(() {
                              _dragFraction = nextFrac;
                              _currentPage = target;
                            });
                            if (_pdfController.isReady) {
                              _pdfController.goToPage(
                                pageNumber: target,
                                anchor: PdfPageAnchor.top,
                                duration: Duration.zero,
                              );
                            }
                          },
                          onVerticalDragEnd: (_) {
                            setState(() {
                              _isDraggingThumb = false;
                            });
                            _savePage(_currentPage);
                          },
                          onVerticalDragCancel: () {
                            setState(() {
                              _isDraggingThumb = false;
                            });
                          },
                          child: Container(
                            width: thumbWidth,
                            height: thumbHeight,
                            decoration: BoxDecoration(
                              color: kImperialRed,
                              borderRadius: const BorderRadius.only(
                                topLeft: Radius.circular(14),
                                bottomLeft: Radius.circular(14),
                              ),
                              border: Border.all(
                                color: kImperialGold,
                                width: 1.2,
                              ),
                              boxShadow: [
                                BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.28),
                                  blurRadius: 5,
                                  offset: const Offset(-1, 2),
                                ),
                              ],
                            ),
                            alignment: Alignment.center,
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                const Icon(
                                  Icons.search_rounded,
                                  size: 12,
                                  color: Color(0xFFFFECB3),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  '$_currentPage',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 12,
                                    fontWeight: FontWeight.bold,
                                    height: 1.1,
                                  ),
                                ),
                                const Icon(
                                  Icons.unfold_more_rounded,
                                  size: 13,
                                  color: Color(0xFFFFECB3),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
    );
  }
}

// ============================================================================
// 14. GLOBAL BACKGROUND AUDIO PLAYER SCREEN (WITH ❤️ FAVORITE TRACKS BAR)
// ============================================================================

class LessonAudioPlayerScreen extends StatefulWidget {
  final String courseId;
  final String courseTitle;
  final List<String> allLessonNames;
  final Map<String, List<File>> allLessonTracks;
  final int initialLessonIndex;
  final AppState appState;

  const LessonAudioPlayerScreen({
    super.key,
    required this.courseId,
    required this.courseTitle,
    required this.allLessonNames,
    required this.allLessonTracks,
    required this.initialLessonIndex,
    required this.appState,
  });

  @override
  State<LessonAudioPlayerScreen> createState() =>
      _LessonAudioPlayerScreenState();
}

class _LessonAudioPlayerScreenState extends State<LessonAudioPlayerScreen> {
  final GlobalAudioService _audio = GlobalAudioService.instance;

  @override
  void initState() {
    super.initState();
    Future.microtask(() => _audio.setHideGlobalMiniPlayer(true));
    final alreadyPlayingSame = _audio.courseId == widget.courseId &&
        _audio.lessonIndex == widget.initialLessonIndex &&
        _audio.hasLoadedLesson;

    if (!alreadyPlayingSame) {
      _audio.loadLessonAndPlay(
        courseId: widget.courseId,
        courseTitle: widget.courseTitle,
        allLessonNames: widget.allLessonNames,
        allLessonTracks: widget.allLessonTracks,
        lessonIndex: widget.initialLessonIndex,
        initialTrackIndex: 0,
        autoPlay: true,
      );
    }
  }

  @override
  void dispose() {
    _audio.setHideGlobalMiniPlayer(false);
    super.dispose();
  }

  String _fmt(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  List<File> _getCourseFavorites() {
    final favPaths = widget.appState.getFavoriteTrackPaths(widget.courseId);
    if (favPaths.isEmpty) return [];
    final list = <File>[];
    for (final entry in widget.allLessonTracks.entries) {
      if (entry.key == '❤️ Favorites') continue;
      for (final f in entry.value) {
        if (favPaths.contains(f.path)) {
          list.add(f);
        }
      }
    }
    return list;
  }

  void _playFavoritesFromBar(List<File> favFiles) {
    const favKey = '❤️ Favorites';
    final baseNames = widget.allLessonNames
        .where((n) => n != favKey)
        .toList();
    final updatedNames = [favKey, ...baseNames];
    final updatedTracks = <String, List<File>>{
      favKey: favFiles,
      for (final n in baseNames) n: widget.allLessonTracks[n] ?? [],
    };
    _audio.loadLessonAndPlay(
      courseId: widget.courseId,
      courseTitle: widget.courseTitle,
      allLessonNames: updatedNames,
      allLessonTracks: updatedTracks,
      lessonIndex: 0,
      initialTrackIndex: 0,
      autoPlay: true,
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = widget.appState.isDarkMode;

    return AnimatedBuilder(
      animation: Listenable.merge([widget.appState, _audio]),
      builder: (context, _) {
        final isAllMode = widget.appState.allLessonsContinuous;
        final tracks = _audio.currentTracks;
        final activeLessonName = _audio.currentLessonName.isNotEmpty
            ? _audio.currentLessonName
            : widget.allLessonNames[widget.initialLessonIndex];
        final favFiles = _getCourseFavorites();

        return Scaffold(
          appBar: AppBar(
            title: Text('${widget.courseTitle} • $activeLessonName'),
          ),
          body: Column(
            children: [
              // Level-specific ❤️ Favorites Playlist Bar at Top
              Container(
                width: double.infinity,
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                decoration: BoxDecoration(
                  color: isDark
                      ? const Color(0xFF251515)
                      : const Color(0xFFFFF8F6),
                  border: Border(
                    bottom: BorderSide(
                      color: kImperialRed.withValues(alpha: 0.2),
                    ),
                  ),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.favorite_rounded,
                        size: 17, color: kImperialRed),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        favFiles.isEmpty
                            ? '❤️ Favorites: Tap heart on any track to build playlist'
                            : '❤️ Favorites (${favFiles.length} tracks)',
                        style: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.bold,
                          color: kImperialRed,
                        ),
                      ),
                    ),
                    if (favFiles.isNotEmpty)
                      FilledButton.tonalIcon(
                        style: FilledButton.styleFrom(
                          backgroundColor: kImperialRed,
                          foregroundColor: Colors.white,
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed: () => _playFavoritesFromBar(favFiles),
                        icon: const Icon(Icons.play_arrow_rounded, size: 17),
                        label: const Text(
                          'Play Favorites',
                          style: TextStyle(fontSize: 12),
                        ),
                      ),
                  ],
                ),
              ),
              InkWell(
                onTap: () {
                  widget.appState.setAllLessonsContinuous(!isAllMode);
                },
                child: Container(
                  width: double.infinity,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                  color: isDark
                      ? const Color(0xFF2B1919)
                      : const Color(0xFFFFEFEF),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        isAllMode
                            ? Icons.playlist_play_rounded
                            : Icons.repeat_rounded,
                        size: 17,
                        color: kImperialRed,
                      ),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          isAllMode
                              ? 'All Lessons Continuous (1 → End • Tap to switch)'
                              : 'Lesson-by-Lesson Loop (Current Lesson • Tap to switch)',
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: kImperialRed,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              Expanded(
                child: ListView.builder(
                  padding: const EdgeInsets.all(12),
                  itemCount: tracks.length,
                  itemBuilder: (_, i) {
                    final f = tracks[i];
                    final rawName = f.uri.pathSegments.last
                        .replaceAll('.mp3', '')
                        .replaceAll('.m4a', '');
                    final active = i == _audio.trackIndex;
                    final isFav = widget.appState
                        .isAudioTrackFavorite(widget.courseId, f.path);

                    return Container(
                      margin: const EdgeInsets.only(bottom: 8),
                      decoration: BoxDecoration(
                        color: active
                            ? (isDark
                                ? const Color(0xFF3E2723)
                                : const Color(0xFFFFEBEE))
                            : (isDark ? kNightCard : Colors.white),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: active
                              ? kImperialRed
                              : (isDark
                                  ? Colors.white24
                                  : const Color(0xFFD6CBBF)),
                          width: active ? 1.6 : 1.1,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.04),
                            blurRadius: 3,
                            offset: const Offset(0, 1),
                          ),
                        ],
                      ),
                      child: ListTile(
                        dense: true,
                        leading: Icon(
                          active
                              ? Icons.graphic_eq_rounded
                              : Icons.music_note_rounded,
                          color: active ? kImperialRed : Colors.grey.shade600,
                        ),
                        title: Text(
                          'Track ${i + 1} ($rawName)',
                          style: TextStyle(
                            fontWeight:
                                active ? FontWeight.bold : FontWeight.w600,
                            color: active ? kImperialRed : null,
                          ),
                        ),
                        trailing: IconButton(
                          tooltip: isFav
                              ? 'Remove from Favorites'
                              : 'Add to Favorites',
                          icon: Icon(
                            isFav
                                ? Icons.favorite_rounded
                                : Icons.favorite_border_rounded,
                            color: isFav ? kImperialRed : Colors.grey,
                            size: 21,
                          ),
                          onPressed: () => widget.appState
                              .toggleFavoriteAudioTrack(
                                  widget.courseId, f.path),
                        ),
                        onTap: () => _audio.playTrackAt(i),
                      ),
                    );
                  },
                ),
              ),
              Container(
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
                decoration: BoxDecoration(
                  color: isDark ? kNightCard : Colors.white,
                  borderRadius:
                      const BorderRadius.vertical(top: Radius.circular(18)),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.1),
                      blurRadius: 8,
                      offset: const Offset(0, -2),
                    ),
                  ],
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Text(_fmt(_audio.position),
                            style: const TextStyle(fontSize: 11)),
                        Expanded(
                          child: SizedBox(
                            height: 22,
                            child: SliderTheme(
                              data: SliderTheme.of(context).copyWith(
                                trackHeight: 2.5,
                                thumbShape: const RoundSliderThumbShape(
                                    enabledThumbRadius: 6),
                              ),
                              child: Slider(
                                activeColor: kImperialRed,
                                value: _audio.position.inMilliseconds
                                    .toDouble()
                                    .clamp(
                                        0,
                                        _audio.duration.inMilliseconds
                                                .toDouble() +
                                            1),
                                max: _audio.duration.inMilliseconds.toDouble() +
                                    1,
                                onChanged: (v) {
                                  if (!Platform.isLinux) {
                                    _audio.player.seek(
                                        Duration(milliseconds: v.toInt()));
                                  }
                                },
                              ),
                            ),
                          ),
                        ),
                        Text(_fmt(_audio.duration),
                            style: const TextStyle(fontSize: 11)),
                      ],
                    ),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: [
                        TextButton(
                          style: TextButton.styleFrom(
                            minimumSize: const Size(42, 30),
                            padding: EdgeInsets.zero,
                          ),
                          onPressed: _audio.cycleSpeed,
                          child: Text(
                            '${_audio.speed}x',
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 12.5,
                              color: kImperialRed,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: '-3s Rewind',
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(Icons.fast_rewind_rounded, size: 22),
                          onPressed: () => _audio.rewindSeconds(3),
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(Icons.skip_previous_rounded,
                              size: 26),
                          onPressed: _audio.previousTrack,
                        ),
                        FilledButton(
                          style: FilledButton.styleFrom(
                            backgroundColor: kImperialRed,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                            minimumSize: const Size(46, 38),
                            padding: const EdgeInsets.symmetric(
                                horizontal: 14, vertical: 8),
                          ),
                          onPressed: _audio.togglePlayPause,
                          child: Icon(
                            _audio.isPlaying
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                            size: 24,
                          ),
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          icon: const Icon(Icons.skip_next_rounded, size: 26),
                          onPressed: _audio.nextTrack,
                        ),
                        IconButton(
                          tooltip: 'Repeat Single Track',
                          visualDensity: VisualDensity.compact,
                          icon: Icon(
                            Icons.repeat_one_rounded,
                            size: 22,
                            color: _audio.singleTrackLoop
                                ? kImperialRed
                                : Colors.grey,
                          ),
                          onPressed: _audio.toggleSingleTrackLoop,
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

// ============================================================================
// 15A. PERSONAL PDF GRAMMAR & NOTES
// ============================================================================

class PersonalPdfNotesScreen extends StatefulWidget {
  final AppState appState;
  const PersonalPdfNotesScreen({super.key, required this.appState});

  @override
  State<PersonalPdfNotesScreen> createState() => _PersonalPdfNotesScreenState();
}

class _PersonalPdfNotesScreenState extends State<PersonalPdfNotesScreen> {
  final List<ImportedPdfItem> _pdfs = [];

  @override
  void initState() {
    super.initState();
    _loadPdfs();
  }

  Future<void> _loadPdfs() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('imported_pdf_notes');
    if (raw != null) {
      final list = jsonDecode(raw) as List<dynamic>;
      setState(() {
        _pdfs
          ..clear()
          ..addAll(list.map(
              (e) => ImportedPdfItem.fromJson(e as Map<String, dynamic>)));
      });
    }
  }

  Future<void> _savePdfs() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'imported_pdf_notes',
      jsonEncode(_pdfs.map((e) => e.toJson()).toList()),
    );
  }

  Future<void> _pickPdf() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['pdf'],
    );
    if (result != null && result.files.single.path != null) {
      final src = File(result.files.single.path!);
      final name = result.files.single.name;
      final base = await getApplicationDocumentsDirectory();
      final folder = Directory('${base.path}/personal_pdfs');
      if (!await folder.exists()) await folder.create(recursive: true);
      final dest =
          File('${folder.path}/${DateTime.now().millisecondsSinceEpoch}_$name');
      await src.copy(dest.path);
      setState(() {
        _pdfs.insert(0, ImportedPdfItem(name: name, path: dest.path));
      });
      await _savePdfs();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('My Grammar & Notes')),
      floatingActionButton: FloatingActionButton.extended(
        backgroundColor: kImperialRed,
        foregroundColor: Colors.white,
        onPressed: _pickPdf,
        icon: const Icon(Icons.upload_file_rounded),
        label: const Text('Import PDF'),
      ),
      body: _pdfs.isEmpty
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: Text(
                  'Tap "Import PDF" below to add your own grammar books or study notes from your phone/SD card.',
                  textAlign: TextAlign.center,
                ),
              ),
            )
          : ReorderableListView.builder(
              padding: const EdgeInsets.fromLTRB(14, 14, 14, 80),
              itemCount: _pdfs.length,
              onReorder: (oldIndex, newIndex) async {
                setState(() {
                  if (newIndex > oldIndex) newIndex -= 1;
                  final item = _pdfs.removeAt(oldIndex);
                  _pdfs.insert(newIndex, item);
                });
                await _savePdfs();
              },
              itemBuilder: (_, i) {
                final item = _pdfs[i];
                return Card(
                  key: ValueKey('${item.path}_$i'),
                  margin: const EdgeInsets.only(bottom: 10),
                  child: ListTile(
                    leading: const Icon(Icons.picture_as_pdf_rounded,
                        color: kImperialRed),
                    title: Text(
                      item.name,
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    subtitle:
                        const Text('Tap to read • Hold & drag to reorder'),
                    onTap: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => FastPdfReaderScreen(
                            courseId: 'personal_${item.name.hashCode}',
                            title: item.name,
                            filePath: item.path,
                            appState: widget.appState,
                          ),
                        ),
                      );
                    },
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          tooltip: 'Delete PDF',
                          icon: const Icon(Icons.delete_outline_rounded,
                              color: Colors.red),
                          onPressed: () async {
                            final ok = await showConfirmDeleteDialog(
                              context,
                              title: 'Delete Grammar PDF?',
                              message:
                                  'Are you sure you want to delete "${item.name}"?',
                            );
                            if (!ok) return;
                            final f = File(item.path);
                            if (await f.exists()) await f.delete();
                            setState(() => _pdfs.removeAt(i));
                            await _savePdfs();
                          },
                        ),
                        const Icon(Icons.drag_handle_rounded,
                            color: Colors.grey),
                      ],
                    ),
                  ),
                );
              },
            ),
    );
  }
}

// ============================================================================
// 15B. QUICK TEXT STUDY NOTES SCREEN
// ============================================================================

class QuickNotesScreen extends StatefulWidget {
  const QuickNotesScreen({super.key});

  @override
  State<QuickNotesScreen> createState() => _QuickNotesScreenState();
}

class _QuickNotesScreenState extends State<QuickNotesScreen> {
  final List<UserNote> _notes = [];

  @override
  void initState() {
    super.initState();
    _loadNotes();
  }

  Future<void> _loadNotes() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('user_notes_list');
    if (raw != null) {
      final list = jsonDecode(raw) as List<dynamic>;
      setState(() {
        _notes
          ..clear()
          ..addAll(list
              .map((e) => UserNote.fromJson(e as Map<String, dynamic>)));
      });
    }
  }

  Future<void> _saveNotes() async {
    final prefs = await SharedPreferences.getInstance();
    final encoded = jsonEncode(_notes.map((n) => n.toJson()).toList());
    await prefs.setString('user_notes_list', encoded);
  }

  void _openEditor({int? index}) {
    final titleCtrl =
        TextEditingController(text: index != null ? _notes[index].title : '');
    final bodyCtrl =
        TextEditingController(text: index != null ? _notes[index].body : '');

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(index == null ? 'New Study Note' : 'Edit Note'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: titleCtrl,
              decoration: const InputDecoration(labelText: 'Title'),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: bodyCtrl,
              maxLines: 5,
              decoration: const InputDecoration(labelText: 'Details'),
            ),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: kImperialRed),
            onPressed: () {
              final item = UserNote(
                title: titleCtrl.text.trim().isEmpty
                    ? 'Untitled Note'
                    : titleCtrl.text.trim(),
                body: bodyCtrl.text.trim(),
              );
              setState(() {
                if (index == null) {
                  _notes.insert(0, item);
                } else {
                  _notes[index] = item;
                }
              });
              _saveNotes();
              Navigator.pop(ctx);
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Quick Study Notes')),
      floatingActionButton: FloatingActionButton(
        backgroundColor: kImperialRed,
        foregroundColor: Colors.white,
        onPressed: () => _openEditor(),
        child: const Icon(Icons.add_rounded),
      ),
      body: _notes.isEmpty
          ? const Center(
              child: Text('Tap + to write quick Mandarin grammar notes.'),
            )
          : ListView.builder(
              padding: const EdgeInsets.all(14),
              itemCount: _notes.length,
              itemBuilder: (_, i) {
                final n = _notes[i];
                return Card(
                  child: ListTile(
                    title: Text(
                      n.title,
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    subtitle: Text(
                      n.body,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                    onTap: () => _openEditor(index: i),
                    trailing: IconButton(
                      tooltip: 'Delete Note',
                      icon: const Icon(Icons.delete_outline_rounded,
                          color: Colors.red),
                      onPressed: () async {
                        final ok = await showConfirmDeleteDialog(
                          context,
                          title: 'Delete Study Note?',
                          message:
                              'Are you sure you want to delete "${n.title}"?',
                        );
                        if (!ok) return;
                        setState(() => _notes.removeAt(i));
                        await _saveNotes();
                      },
                    ),
                  ),
                );
              },
            ),
    );
  }
}

// ============================================================================
// 16. OFFLINE STORAGE MANAGER
// ============================================================================

class _CourseStorageEntry {
  final HskCourseItem course;
  final File? pdfFile;
  final double pdfMb;
  final Directory? audioDir;
  final double audioMb;

  const _CourseStorageEntry({
    required this.course,
    required this.pdfFile,
    required this.pdfMb,
    required this.audioDir,
    required this.audioMb,
  });
}

class StorageManagerScreen extends StatefulWidget {
  const StorageManagerScreen({super.key});

  @override
  State<StorageManagerScreen> createState() => _StorageManagerScreenState();
}

class _StorageManagerScreenState extends State<StorageManagerScreen> {
  List<_CourseStorageEntry> _entries = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _scan();
  }

  double _dirSizeMb(Directory dir) {
    int total = 0;
    for (final entity in dir.listSync(recursive: true)) {
      if (entity is File) total += entity.lengthSync();
    }
    return total / (1024 * 1024);
  }

  Future<void> _scan() async {
    final base = await getApplicationDocumentsDirectory();
    final found = <_CourseStorageEntry>[];

    for (final course in kAllCourses) {
      final courseDir = Directory('${base.path}/hsk_offline/${course.id}');
      if (!await courseDir.exists()) continue;

      final pdf = File('${courseDir.path}/${course.primaryPdfName}');
      final hasPdf = pdf.existsSync();
      final pdfMb = hasPdf ? pdf.lengthSync() / (1024 * 1024) : 0.0;

      final audioDir = Directory('${courseDir.path}/audio');
      final hasAudio =
          audioDir.existsSync() && audioDir.listSync().isNotEmpty;
      final audioMb = hasAudio ? _dirSizeMb(audioDir) : 0.0;

      if (hasPdf || hasAudio) {
        found.add(_CourseStorageEntry(
          course: course,
          pdfFile: hasPdf ? pdf : null,
          pdfMb: pdfMb,
          audioDir: hasAudio ? audioDir : null,
          audioMb: audioMb,
        ));
      }
    }

    if (!mounted) return;
    setState(() {
      _entries = found;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Manage Offline Storage')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _entries.isEmpty
              ? const Center(child: Text('No offline files downloaded yet.'))
              : ListView.builder(
                  padding: const EdgeInsets.all(14),
                  itemCount: _entries.length,
                  itemBuilder: (_, i) {
                    final item = _entries[i];
                    return Card(
                      margin: const EdgeInsets.only(bottom: 12),
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              item.course.title,
                              style: const TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.bold,
                                color: kImperialRed,
                              ),
                            ),
                            const Divider(),
                            if (item.pdfFile != null)
                              ListTile(
                                contentPadding: EdgeInsets.zero,
                                dense: true,
                                leading: const Icon(
                                    Icons.picture_as_pdf_rounded,
                                    color: kImperialRed),
                                title: const Text(
                                  'Textbook PDF',
                                  style: TextStyle(fontWeight: FontWeight.bold),
                                ),
                                subtitle: Text(
                                    '${item.pdfMb.toStringAsFixed(1)} MB'),
                                trailing: IconButton(
                                  tooltip: 'Delete PDF',
                                  icon: const Icon(Icons.delete_outline_rounded,
                                      color: Colors.red),
                                  onPressed: () async {
                                    final ok = await showConfirmDeleteDialog(
                                      context,
                                      title: 'Delete Textbook PDF?',
                                      message:
                                          'Delete ${item.course.title} PDF (${item.pdfMb.toStringAsFixed(1)} MB)?',
                                    );
                                    if (!ok) return;
                                    await item.pdfFile!.delete();
                                    _scan();
                                  },
                                ),
                              ),
                            if (item.audioDir != null)
                              ListTile(
                                contentPadding: EdgeInsets.zero,
                                dense: true,
                                leading: const Icon(Icons.headphones_rounded,
                                    color: kImperialRed),
                                title: const Text(
                                  'Audio Lessons Pack',
                                  style: TextStyle(fontWeight: FontWeight.bold),
                                ),
                                subtitle: Text(
                                    '${item.audioMb.toStringAsFixed(1)} MB'),
                                trailing: IconButton(
                                  tooltip: 'Delete Audio',
                                  icon: const Icon(Icons.delete_outline_rounded,
                                      color: Colors.red),
                                  onPressed: () async {
                                    final ok = await showConfirmDeleteDialog(
                                      context,
                                      title: 'Delete Audio Pack?',
                                      message:
                                          'Delete ${item.course.title} Audio (${item.audioMb.toStringAsFixed(1)} MB)?',
                                    );
                                    if (!ok) return;
                                    await item.audioDir!
                                        .delete(recursive: true);
                                    _scan();
                                  },
                                ),
                              ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
    );
  }
}

// ============================================================================
// 17. SETTINGS SCREEN (TTS, ANIMATION SPEED, DIALOGUE TOGGLES & WIDGET)
// ============================================================================

class SettingsScreen extends StatefulWidget {
  final AppState appState;
  const SettingsScreen({super.key, required this.appState});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  Future<void> _openWidgetTopicsDialog() async {
    final allTags = VocabRepository.instance.getAllCustomDiaryTags();
    final currentSelected =
        Set<String>.from(widget.appState.widgetDiaryTags);

    final result = await showDialog<Set<String>>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return AlertDialog(
              title: const Text(
                'Widget Profession & Daily Topics',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 17),
              ),
              content: SizedBox(
                width: double.maxFinite,
                height: 380,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Select which Profession, Garments, or Daily Life departments appear on your Home Screen Widget:',
                      style: TextStyle(fontSize: 12.5, color: Colors.grey),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        TextButton(
                          onPressed: () {
                            setDialogState(() {
                              currentSelected.addAll(allTags);
                            });
                          },
                          child: const Text('Select All'),
                        ),
                        TextButton(
                          onPressed: () {
                            setDialogState(() {
                              currentSelected.clear();
                            });
                          },
                          child: const Text('Clear All'),
                        ),
                      ],
                    ),
                    Expanded(
                      child: ListView.builder(
                        itemCount: allTags.length,
                        itemBuilder: (_, idx) {
                          final tag = allTags[idx];
                          final checked = currentSelected.contains(tag);
                          return CheckboxListTile(
                            dense: true,
                            activeColor: kImperialRed,
                            title: Text(
                              tag,
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                                fontSize: 13.5,
                              ),
                            ),
                            value: checked,
                            onChanged: (v) {
                              setDialogState(() {
                                if (v == true) {
                                  currentSelected.add(tag);
                                } else {
                                  currentSelected.remove(tag);
                                }
                              });
                            },
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  style: FilledButton.styleFrom(backgroundColor: kImperialRed),
                  onPressed: () => Navigator.pop(ctx, currentSelected),
                  child: const Text('OK / Save'),
                ),
              ],
            );
          },
        );
      },
    );

    if (result != null) {
      await widget.appState.saveWidgetDiaryTags(result);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
                'Updated Home Widget with ${result.length} Profession & Daily topics!'),
            backgroundColor: Colors.green,
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = widget.appState.isDarkMode;
    final optionTitleStyle = TextStyle(
      fontWeight: FontWeight.bold,
      fontSize: 15,
      color: isDark ? Colors.white : const Color(0xFF1F1F1F),
    );
    final totalDiaryTags =
        VocabRepository.instance.getAllCustomDiaryTags().length;
    final activeWidgetDiaryCount = widget.appState.widgetDiaryTags.length;

    return AnimatedBuilder(
      animation: widget.appState,
      builder: (context, _) {
        final isMaleVoice = TtsService.instance.voiceGender == 'male';
        final animSec = widget.appState.strokeAnimSeconds;
        return Scaffold(
          appBar: AppBar(title: const Text('Settings')),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              // 1. APPEARANCE
              Text(
                'APPEARANCE',
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 12.5,
                  letterSpacing: 0.8,
                  color: isDark ? const Color(0xFFEF5350) : kImperialRed,
                ),
              ),
              const SizedBox(height: 6),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('Night Study Dark Mode', style: optionTitleStyle),
                subtitle: const Text(
                    'Switch between Porcelain White and Dark Theme'),
                value: widget.appState.isDarkMode,
                onChanged: widget.appState.toggleDarkMode,
              ),
              const Divider(),
              const SizedBox(height: 6),

              // 2. HANZI WRITING ANIMATION SPEED (1s - 5s)
              Text(
                'HANZI WRITING & ANIMATION',
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 12.5,
                  letterSpacing: 0.8,
                  color: isDark ? const Color(0xFFEF5350) : kImperialRed,
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Stroke Animation Speed', style: optionTitleStyle),
                        const Text(
                          'Duration per stroke (1s fast – 5s slow)',
                          style: TextStyle(fontSize: 12, color: Colors.grey),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.remove_circle_outline_rounded,
                        color: kImperialRed),
                    onPressed: animSec > 1
                        ? () => widget.appState
                            .setStrokeAnimSeconds(animSec - 1)
                        : null,
                  ),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: kImperialRed.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      '${animSec}s',
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 14,
                        color: kImperialRed,
                      ),
                    ),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.add_circle_outline_rounded,
                        color: kImperialRed),
                    onPressed: animSec < 5
                        ? () => widget.appState
                            .setStrokeAnimSeconds(animSec + 1)
                        : null,
                  ),
                ],
              ),
              const Divider(),
              const SizedBox(height: 6),

              // 3. DIALOGUE DISPLAY OPTIONS
              Text(
                'DIALOGUE DISPLAY OPTIONS',
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 12.5,
                  letterSpacing: 0.8,
                  color: isDark ? const Color(0xFFEF5350) : kImperialRed,
                ),
              ),
              const SizedBox(height: 4),
              const Text(
                'Chinese (Hanzi) is always shown. Toggle extra layers below for reading practice:',
                style: TextStyle(fontSize: 12, color: Colors.grey),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('Show Pinyin & Pronunciation',
                    style: optionTitleStyle),
                value: widget.appState.dialogueShowPinyin,
                onChanged: widget.appState.setDialogueShowPinyin,
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('Show Bangla & English Meaning',
                    style: optionTitleStyle),
                value: widget.appState.dialogueShowMeaning,
                onChanged: widget.appState.setDialogueShowMeaning,
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title:
                    Text('Show Word-by-Word (শব্দে শব্দে)', style: optionTitleStyle),
                value: widget.appState.dialogueShowWordByWord,
                onChanged: widget.appState.setDialogueShowWordByWord,
              ),
              const Divider(),
              const SizedBox(height: 6),

              // 4. GOOGLE TTS PRONUNCIATION SETTINGS
              Text(
                'MANDARIN PRONUNCIATION (GOOGLE TTS)',
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 12.5,
                  letterSpacing: 0.8,
                  color: isDark ? const Color(0xFFEF5350) : kImperialRed,
                ),
              ),
              const SizedBox(height: 10),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text('TTS Speech Speed', style: optionTitleStyle),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                    decoration: BoxDecoration(
                      color: kImperialRed.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      '${widget.appState.ttsSpeed.toStringAsFixed(1)}x',
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        color: kImperialRed,
                      ),
                    ),
                  ),
                ],
              ),
              Slider(
                activeColor: kImperialRed,
                min: 0.6,
                max: 1.2,
                divisions: 6,
                value: widget.appState.ttsSpeed.clamp(0.6, 1.2),
                label: '${widget.appState.ttsSpeed.toStringAsFixed(1)}x',
                onChanged: (v) => widget.appState.setTtsSpeed(v),
              ),
              const SizedBox(height: 4),
              Row(
                children: [
                  Expanded(
                    child: ChoiceChip(
                      avatar: Icon(
                        Icons.face_3_rounded,
                        size: 18,
                        color: !isMaleVoice ? Colors.white : kImperialRed,
                      ),
                      label: Text(
                        'Female Voice',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          color: !isMaleVoice ? Colors.white : null,
                        ),
                      ),
                      selected: !isMaleVoice,
                      selectedColor: kImperialRed,
                      showCheckmark: false,
                      onSelected: (_) async {
                        await TtsService.instance.setVoiceGender('female');
                        if (mounted) setState(() {});
                      },
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: ChoiceChip(
                      avatar: Icon(
                        Icons.face_6_rounded,
                        size: 18,
                        color: isMaleVoice ? Colors.white : kImperialRed,
                      ),
                      label: Text(
                        'Male Voice',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          color: isMaleVoice ? Colors.white : null,
                        ),
                      ),
                      selected: isMaleVoice,
                      selectedColor: kImperialRed,
                      showCheckmark: false,
                      onSelected: (_) async {
                        await TtsService.instance.setVoiceGender('male');
                        if (mounted) setState(() {});
                      },
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    'Range: 0.6x (Slow) to 1.2x (Fast)',
                    style: TextStyle(fontSize: 12, color: Colors.grey),
                  ),
                  TextButton.icon(
                    onPressed: () =>
                        TtsService.instance.speak('你好，欢迎学习汉语'),
                    icon: const Icon(Icons.volume_up_rounded,
                        size: 18, color: kImperialRed),
                    label: const Text(
                      'Test Voice',
                      style: TextStyle(
                        color: kImperialRed,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ],
              ),
              const Divider(),
              const SizedBox(height: 6),

              // 5. ANDROID HOME SCREEN WIDGET
              Text(
                'ANDROID HOME SCREEN WIDGET',
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 12.5,
                  letterSpacing: 0.8,
                  color: isDark ? const Color(0xFFEF5350) : kImperialRed,
                ),
              ),
              const SizedBox(height: 4),
              const Text(
                'Select which HSK levels, starred favorites, or specific work fields appear randomly on your home screen widget:',
                style: TextStyle(fontSize: 12.5, color: Colors.grey),
              ),
              const SizedBox(height: 10),
              FilterChip(
                avatar: Icon(
                  Icons.star_rounded,
                  size: 18,
                  color: widget.appState.widgetEnabledLevels
                          .contains(HskHomeWidgetManager.favoritesTopicId)
                      ? Colors.white
                      : const Color(0xFFD4AF37),
                ),
                label: Text(
                  'My Favorites (${widget.appState.favoriteWordKeys.length} Starred Words)',
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    color: widget.appState.widgetEnabledLevels
                            .contains(HskHomeWidgetManager.favoritesTopicId)
                        ? Colors.white
                        : null,
                  ),
                ),
                selected: widget.appState.widgetEnabledLevels
                    .contains(HskHomeWidgetManager.favoritesTopicId),
                selectedColor: kImperialRed,
                checkmarkColor: Colors.white,
                onSelected: (val) => widget.appState.toggleWidgetLevel(
                    HskHomeWidgetManager.favoritesTopicId, val),
              ),
              const SizedBox(height: 10),
              const Text(
                'Core HSK Levels:',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: HskHomeWidgetManager.coreHskOptions.map((opt) {
                  final active =
                      widget.appState.widgetEnabledLevels.contains(opt.id);
                  return FilterChip(
                    label: Text(
                      opt.chipLabel,
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        color: active ? Colors.white : null,
                      ),
                    ),
                    selected: active,
                    selectedColor: kImperialRed,
                    checkmarkColor: Colors.white,
                    onSelected: (val) =>
                        widget.appState.toggleWidgetLevel(opt.id, val),
                  );
                }).toList(),
              ),
              const SizedBox(height: 14),
              const Text(
                'Professional & Daily Life Topics (Select your specific field):',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: kImperialRed,
                    side: const BorderSide(color: kImperialRed, width: 1.3),
                    padding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 12),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  onPressed: _openWidgetTopicsDialog,
                  icon: const Icon(Icons.checklist_rounded),
                  label: Text(
                    'Choose Work & Daily Topics ($activeWidgetDiaryCount of $totalDiaryTags Selected)',
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                ),
              ),
              const Divider(),
              const SizedBox(height: 6),

              // 6. AUDIO STUDY PREFERENCES
              Text(
                'AUDIO STUDY PREFERENCES',
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 12.5,
                  letterSpacing: 0.8,
                  color: isDark ? const Color(0xFFEF5350) : kImperialRed,
                ),
              ),
              const SizedBox(height: 8),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('Audio Playback Mode', style: optionTitleStyle),
                subtitle: Text(
                  widget.appState.allLessonsContinuous
                      ? 'All Lessons Continuous (1 → End)'
                      : 'Lesson-by-Lesson Loop (Current Lesson)',
                ),
                trailing: DropdownButton<bool>(
                  value: widget.appState.allLessonsContinuous,
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 13.5,
                    color: isDark ? Colors.white : Colors.black87,
                  ),
                  items: const [
                    DropdownMenuItem(
                        value: false, child: Text('Lesson Loop')),
                    DropdownMenuItem(
                        value: true, child: Text('All Lessons')),
                  ],
                  onChanged: (v) {
                    if (v != null) widget.appState.setAllLessonsContinuous(v);
                  },
                ),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('Default Playback Speed', style: optionTitleStyle),
                trailing: DropdownButton<double>(
                  value: widget.appState.defaultSpeed,
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 13.5,
                    color: isDark ? Colors.white : Colors.black87,
                  ),
                  items: const [
                    DropdownMenuItem(value: 0.75, child: Text('0.75x')),
                    DropdownMenuItem(
                        value: 1.0, child: Text('1.0x (Normal)')),
                    DropdownMenuItem(value: 1.25, child: Text('1.25x')),
                  ],
                  onChanged: (v) {
                    if (v != null) widget.appState.setDefaultSpeed(v);
                  },
                ),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('Pause Gap Between Tracks (Shadowing)',
                    style: optionTitleStyle),
                subtitle:
                    const Text('Extra pause in audio mode to repeat aloud'),
                trailing: DropdownButton<int>(
                  value: widget.appState.shadowingGapSeconds,
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 13.5,
                    color: isDark ? Colors.white : Colors.black87,
                  ),
                  items: const [
                    DropdownMenuItem(value: 0, child: Text('0 sec')),
                    DropdownMenuItem(value: 2, child: Text('2 sec')),
                    DropdownMenuItem(value: 4, child: Text('4 sec')),
                  ],
                  onChanged: (v) {
                    if (v != null) widget.appState.setShadowingGap(v);
                  },
                ),
              ),
              const Divider(),
              const SizedBox(height: 6),

              // 7. OFFLINE STORAGE
              Text(
                'OFFLINE STORAGE',
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 12.5,
                  letterSpacing: 0.8,
                  color: isDark ? const Color(0xFFEF5350) : kImperialRed,
                ),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.sd_storage_rounded,
                    color: kImperialRed),
                title: Text('Manage Offline Storage', style: optionTitleStyle),
                subtitle: const Text(
                    'Select and delete individual HSK levels, audio packs, or PDFs'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                        builder: (_) => const StorageManagerScreen()),
                  );
                },
              ),
            ],
          ),
        );
      },
    );
  }
}

// ============================================================================
// 17B. SEPARATE ABOUT SCREEN (DETAILED GUIDE, OFFLINE VOICE & MENTORS)
// ============================================================================

class AboutScreen extends StatefulWidget {
  final AppState appState;
  const AboutScreen({super.key, required this.appState});

  @override
  State<AboutScreen> createState() => _AboutScreenState();
}

class _AboutScreenState extends State<AboutScreen> {
  final PageController _photoController = PageController();
  int _photoIndex = 0;

  static const List<String> _groupPhotos = [
    'assets/group1.jpg',
    'assets/group2.jpg',
    'assets/group3.jpg',
  ];

  @override
  void dispose() {
    _photoController.dispose();
    super.dispose();
  }

  Widget _buildGuideItem(
    bool isDark, {
    required IconData icon,
    required String title,
    required String description,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 11),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            margin: const EdgeInsets.only(top: 2),
            padding: const EdgeInsets.all(6),
            decoration: BoxDecoration(
              color: kImperialRed.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(icon, size: 16, color: kImperialRed),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: RichText(
              text: TextSpan(
                style: TextStyle(
                  fontSize: 13.2,
                  height: 1.48,
                  color: isDark ? Colors.white70 : Colors.black87,
                ),
                children: [
                  TextSpan(
                    text: '$title: ',
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      color: isDark ? Colors.white : const Color(0xFF4A060B),
                    ),
                  ),
                  TextSpan(text: description),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = widget.appState.isDarkMode;

    return Scaffold(
      appBar: AppBar(title: const Text('About')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          // 1. DETAILED USER GUIDE (MATCHING ALL 6 WELCOME FEATURES)
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: isDark ? kNightCard : kWarmCream,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: isDark ? Colors.white12 : const Color(0xFFE5DCCB),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.menu_book_rounded,
                        color: kImperialRed, size: 20),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'How to Use HSK Study (Complete Guide)',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                          color:
                              isDark ? const Color(0xFFEF5350) : kImperialRed,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                _buildGuideItem(
                  isDark,
                  icon: Icons.picture_as_pdf_rounded,
                  title: 'HSK 1–6 Books & Audio Player',
                  description:
                      'Select any HSK level (1–6) on the Home screen and download its Textbook PDF and Audio ZIP once to study 100% offline. Inside the PDF reader, drag the right-side red page pill to scroll fast or tap it to jump directly to any page number. Use the bottom audio bar for speed control (0.75x–1.25x), -5s rewind, single/lesson loop, and shadowing pause gaps.',
                ),
                _buildGuideItem(
                  isDark,
                  icon: Icons.headphones_rounded,
                  title: 'Listening & Tone Quiz (1,200+ Words)',
                  description:
                      'Open the left menu (Drawer) and tap "Listening & Tone Quiz" to test your ear across Core 100 or all HSK 1–4B vocabulary (1,200+ words). Listen to the spoken word and pick the exact Pinyin tone mark. You can switch between 1→End, End→1, or Random order, jump to any word number with "Go #", and resume automatically where you left off.',
                ),
                _buildGuideItem(
                  isDark,
                  icon: Icons.brush_rounded,
                  title: 'Hanzi Writing & Dialogues',
                  description:
                      'Explore "Dialogues & Pinyin Mastery" in the menu to read HSK 1–4B chapter dialogues with word-by-word Bangla & English meanings, master the 21 Initials, 36 Finals, Tone Sandhi rules, and Minimal Pairs, or practice character proportions inside the "Hanzi Writing Course" stroke grid.',
                ),
                _buildGuideItem(
                  isDark,
                  icon: Icons.translate_rounded,
                  title: 'Vocab Bank & Smart Dictionary',
                  description:
                      'Use the top Home search bar to search instantly by English, Pinyin, Hanzi, or Bangla. In HSK 1–3, words are color-coded by Part of Speech (Verbs in Red, Nouns in Blue, Pronouns in Green). Tap any card to hear clear Mandarin pronunciation or tap ⭐ to save words and lessons to My Favorites.',
                ),
                _buildGuideItem(
                  isDark,
                  icon: Icons.widgets_rounded,
                  title: 'Widget & Voice Settings',
                  description:
                      'Long-press your Android home screen to add the 4×1 HSK Study live vocabulary widget. In Settings, choose which HSK levels, Favorites, or profession/daily topics appear on your widget, switch between built-in offline voices, adjust speech speed, toggle Dark Mode, or manage downloaded storage.',
                ),
                _buildGuideItem(
                  isDark,
                  icon: Icons.edit_note_rounded,
                  title: 'My Grammar & Personal Notes',
                  description:
                      'Tap "My Grammar & Notes" on the Home screen to import your own PDF books from phone storage or SD card, or use "Quick Study Notes" in the menu to write and save personal Mandarin notes offline.',
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),

          // 2. BUILT-IN OFFLINE VOICE ENGINE & TTS NOTE (ENGLISH)
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: isDark ? kNightCard : const Color(0xFFFFF8EE),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: kImperialGold.withValues(alpha: 0.65),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.record_voice_over_rounded,
                        color: kImperialRed, size: 20),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Built-in Offline Mandarin Voice Engine',
                        style: TextStyle(
                          fontSize: 15.5,
                          fontWeight: FontWeight.bold,
                          color: isDark
                              ? const Color(0xFFEF5350)
                              : kImperialRed,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  'HSK Study includes a built-in, automatic offline Mandarin voice engine (Dual Neural Voices) that pronounces vocabulary cards, Pinyin tiles, Tone Quiz words, and dialogues clearly without needing any internet connection. You can switch between Voice 1 and Voice 2 or adjust speaking speed anytime in Settings.\n\n'
                  'As a secondary fallback on older devices, the app can also use your phone’s Google Text-to-Speech (TTS) engine if the Chinese (zh-CN) voice pack is installed.',
                  style: TextStyle(
                    fontSize: 13.2,
                    height: 1.48,
                    color: isDark ? Colors.white70 : Colors.black87,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),

          // 3. DEVELOPER'S HUMBLE REQUEST & PRAYER NOTE (ENGLISH)
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: isDark
                  ? const Color(0xFF261717)
                  : const Color(0xFFFFF2F2),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: kImperialRed.withValues(alpha: 0.45),
                width: 1.3,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.volunteer_activism_rounded,
                        color: kImperialRed, size: 20),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        "Developer's Note & Humble Request",
                        style: TextStyle(
                          fontSize: 15.5,
                          fontWeight: FontWeight.bold,
                          color: isDark
                              ? const Color(0xFFEF5350)
                              : kImperialRed,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  'Since I am not a native Chinese speaker, there may be unintentional mistakes in the Bengali pronunciations or meanings written alongside the Mandarin words. While Bengali transliterations are included to assist beginners, please rely on the built-in native audio and offline Mandarin voice engine for accurate pronunciation.\n\n'
                  'Please forgive any unintentional errors, and kindly keep me (AHM) in your prayers so that Allah grants me the strength and wisdom to build even better tools for learners.',
                  style: TextStyle(
                    fontSize: 13.2,
                    height: 1.5,
                    color: isDark ? Colors.white70 : Colors.black87,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),

          // 4. ABOUT AHM & CREDITS
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: isDark ? kNightCard : kWarmCream,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: isDark ? Colors.white12 : const Color(0xFFE5DCCB),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'About HSK Study',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    color: isDark ? const Color(0xFFEF5350) : kImperialRed,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  'The first step to mastering Mandarin Chinese is tuning your ear to authentic native pronunciation, tones, and natural speech rhythm. HSK Study is designed as a clean, distraction-free companion for learners around the world—bringing structured HSK 1–6 textbook lessons, continuous chapter-by-chapter audio playback, and the ability to add your own personal grammar PDFs in one place.',
                  style: TextStyle(
                    fontSize: 13.5,
                    height: 1.45,
                    color: isDark ? Colors.white70 : Colors.black87,
                  ),
                ),
                const SizedBox(height: 12),
                const Text(
                  'Curated & Initiated by: AHM',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 14),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: kImperialRed,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                    onPressed: () async {
                      final uri = Uri.parse(kDeveloperFacebookUrl);
                      await launchUrl(uri,
                          mode: LaunchMode.externalApplication);
                    },
                    icon: const Icon(Icons.facebook_rounded),
                    label: const Text('Follow AHM on Facebook'),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),

          // 5. MENTORS & CHINESE HATEKHARI COMMUNITY
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: isDark ? kNightCard : kWarmCream,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: isDark ? Colors.white12 : const Color(0xFFE5DCCB),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Mentors & Learning Community',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    color: isDark ? const Color(0xFFEF5350) : kImperialRed,
                  ),
                ),
                const SizedBox(height: 12),
                ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: SizedBox(
                    height: 185,
                    width: double.infinity,
                    child: PageView.builder(
                      controller: _photoController,
                      itemCount: _groupPhotos.length,
                      onPageChanged: (i) => setState(() => _photoIndex = i),
                      itemBuilder: (_, i) {
                        return Image.asset(
                          _groupPhotos[i],
                          fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) => Container(
                            color: Colors.black12,
                            alignment: Alignment.center,
                            child: const Text('Chinese Hatekhari Class'),
                          ),
                        );
                      },
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: List.generate(
                    _groupPhotos.length,
                    (i) => Container(
                      margin: const EdgeInsets.symmetric(horizontal: 3),
                      width: _photoIndex == i ? 16 : 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: _photoIndex == i
                            ? kImperialRed
                            : Colors.grey.shade400,
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  'Guided & Mentored by:',
                  style: TextStyle(
                    fontSize: 12,
                    color: isDark ? Colors.white60 : Colors.black54,
                  ),
                ),
                const SizedBox(height: 2),
                const Text(
                  'Mr. Jaman & Mr. Mahabub',
                  style:
                      TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                ),
                Text(
                  'Chinese Hatekhari',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: isDark ? const Color(0xFFEF5350) : kImperialRed,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  'Heartfelt gratitude to our respected teachers, Mr. Jaman and Mr. Mahabub, and the Chinese Hatekhari community, whose dedicated guidance, patience, and inspiration made our Mandarin learning journey possible.',
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.45,
                    color: isDark ? Colors.white70 : Colors.black87,
                  ),
                ),
                const SizedBox(height: 14),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: kImperialRed,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                    onPressed: () async {
                      final uri = Uri.parse(
                          'https://www.facebook.com/profile.php?id=61581738629512');
                      await launchUrl(uri,
                          mode: LaunchMode.externalApplication);
                    },
                    icon: const Icon(Icons.facebook_rounded),
                    label: const Text('Visit Chinese Hatekhari on Facebook'),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
