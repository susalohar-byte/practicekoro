import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:supabase_flutter/supabase_flutter.dart';
import '../datasources/local_storage.dart';
import '../models/question_model.dart';
import 'auth_repository.dart';

/// Server-side tests for the signed-in student. Questions come without answer
/// keys; the server grades the attempt and returns answers only afterwards.
class AttemptRepository {
  const AttemptRepository();

  /// Every real test is taken on the server; there is no offline question set.
  static bool usesServer(String testId) =>
      supabaseClient != null && const AuthRepository().session != null;

  SupabaseClient get _db {
    final c = supabaseClient;
    if (c == null) throw const AttemptFailure('Not connected to the server.');
    return c;
  }

  Future<List<QuestionModel>> questions(String testId) async {
    final rows = await _call(
      () =>
          _db.rpc('get_student_exam_questions', params: {'p_test_id': testId}),
    );
    return [
      for (final (i, r) in (rows as List).cast<Map<String, dynamic>>().indexed)
        _question(r, testId, i, withAnswers: false),
    ];
  }

  Future<ServerAttempt> start(String testId) async {
    final res =
        await _call(
              () =>
                  _db.rpc('start_test_attempt', params: {'p_test_id': testId}),
            )
            as Map<String, dynamic>;
    final id = res['attempt_id']?.toString();
    final started = DateTime.tryParse(res['start_time']?.toString() ?? '');
    if (id == null || started == null) {
      throw const AttemptFailure(
        'The test could not be started. Please retry.',
      );
    }
    // The timer is "this phone's clock minus startedAt". The start is moved by
    // the difference between the two clocks, so the countdown matches the
    // server's even when the phone's clock is wrong.
    return ServerAttempt(
      id: id,
      startedAt: onDeviceClock(
        started,
        serverNow: DateTime.tryParse(res['server_time']?.toString() ?? ''),
        deviceNow: DateTime.now(),
      ),
      durationMinutes: (res['duration_minutes'] as num?)?.toInt() ?? 0,
    );
  }

  /// Formats student answers into canonical JSON array payload for backend RPCs,
  /// preventing PostgreSQL "column val does not exist" errors when object maps
  /// are expanded incorrectly by legacy DB migrations.
  static List<Map<String, String>> formatAnswersPayload(Map<String, String> answers) => [
        for (final entry in answers.entries)
          {
            'questionId': entry.key,
            'selectedOption': entry.value,
          },
      ];

  /// Answers the server already holds for an attempt in progress (autosaved
  /// from this or another phone, or from the web). A resumed test starts from
  /// these, so they are not graded as skipped when this phone submits.
  Future<Map<String, String>> savedAnswers(String attemptId) async {
    try {
      final rows = await _db
          .from('attempt_answers')
          .select('question_id, selected_option')
          .eq('attempt_id', attemptId)
          .not('selected_option', 'is', null)
          .timeout(const Duration(seconds: 10));
      return {
        for (final r in (rows as List).cast<Map<String, dynamic>>())
          if ((r['selected_option']?.toString() ?? '').isNotEmpty)
            r['question_id'].toString(): r['selected_option'].toString(),
      };
    } catch (_) {
      return {};
    }
  }

  /// Newest autosave per attempt, so a retry never overwrites a later save
  /// with older answers.
  static final Map<String, int> _saveSeq = {};

  /// The server's start time expressed on this phone's clock. An older server
  /// that sends no `server_time` leaves the start as it is.
  @visibleForTesting
  static DateTime onDeviceClock(
    DateTime started, {
    required DateTime? serverNow,
    required DateTime deviceNow,
  }) {
    final local = started.toLocal();
    return serverNow == null ? local : local.add(deviceNow.difference(serverNow));
  }

  /// Autosave. Never throws, and retries once: a submit that reaches the server
  /// after the deadline is graded from the answers saved here, not from the
  /// ones sent with it.
  Future<void> save(
    String attemptId,
    Map<String, String> answers,
    int seconds, {
    Set<String> cleared = const {},
  }) async {
    final seq = (_saveSeq[attemptId] ?? 0) + 1;
    _saveSeq[attemptId] = seq;
    final params = {
      'p_attempt_id': attemptId,
      'p_answers': [
        ...formatAnswersPayload(answers),
        // The server only updates the questions it is sent, and grades a late
        // submit from what it saved, so a cleared answer is sent as null.
        for (final id in cleared)
          if (!answers.containsKey(id))
            {'questionId': id, 'selectedOption': null},
      ],
      'p_time_spent_seconds': seconds,
    };
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        await _db
            .rpc('save_test_answers', params: params)
            .timeout(const Duration(seconds: 10));
        return;
      } catch (_) {
        if (attempt > 0) return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      if (_saveSeq[attemptId] != seq) return;
    }
  }

  /// Grades on the server and caches the result for the Result screen.
  Future<String> submit({
    required String attemptId,
    required String testId,
    required String testTitle,
    required Map<String, String> answers,
    required Set<String> marked,
    required int seconds,
    List<QuestionModel>? questions,
  }) async {
    final payload = formatAnswersPayload(answers);
    final res =
        await _call(
              () => _db.rpc(
                'submit_test_attempt',
                params: {
                  'p_attempt_id': attemptId,
                  'p_answers': payload,
                  'p_time_spent_seconds': seconds,
                },
              ),
            )
            as Map<String, dynamic>;
    if (res['success'] == false || res['total_marks'] == null) {
      throw const AttemptFailure(
        'Your test could not be submitted. Please retry.',
      );
    }
    final ranks = await currentRanks(attemptId);
    await LocalStorageService.saveAttempt(attemptId, {
      'id': attemptId,
      'source': 'server',
      'test_id': testId,
      'test_title': testTitle,
      'score': _num(res['score']),
      'total_marks': _num(res['total_marks']),
      'percentage': _num(res['percentage']),
      'accuracy': _num(res['accuracy']),
      'correct_count': _int(res['correct_count']),
      'wrong_count': _int(res['wrong_count']),
      'skipped_count': _int(res['skipped_count']),
      'time_spent_seconds': _int(res['time_spent_seconds']) ?? seconds,
      'completed_at': DateTime.now().toIso8601String(),
      'user_answers': answers,
      'marked': marked.toList(),
      if (questions != null && questions.isNotEmpty)
        'questions': questions.map((q) => q.toJson()).toList(),
      // Real server figures only; absent when the server has none.
      if (_num(res['percentile']) != null)
        'percentile': _num(res['percentile']),
      ...?ranks,
    });
    return attemptId;
  }

  /// The attempt's rank figures as they stand on the server now, in the keys
  /// the saved attempt uses. Null when they cannot be fetched.
  ///
  /// A rank moves as other students finish, so the Result screen asks again
  /// instead of showing the figure from the moment of submit for ever.
  Future<Map<String, dynamic>?> currentRanks(String attemptId) async {
    try {
      final ranks =
          await _db
                  .rpc('get_attempt_rankings', params: {'p_attempt_id': attemptId})
                  .timeout(const Duration(seconds: 10))
              as Map<String, dynamic>?;
      if (ranks == null) return null;
      final wb = ranks['westBengal'] as Map<String, dynamic>?;
      final district = ranks['district'] as Map<String, dynamic>?;
      return {
        if (_int(wb?['rank']) != null) 'rank': _int(wb?['rank']),
        if (_int(wb?['participants']) != null)
          'total_participants': _int(wb?['participants']),
        if (district?['name'] != null) 'district': district!['name'].toString(),
        if (_int(district?['rank']) != null)
          'district_rank': _int(district?['rank']),
        if (_int(district?['participants']) != null)
          'district_participants': _int(district?['participants']),
      };
    } catch (_) {
      return null;
    }
  }

  /// Questions with the answer key plus the student's picks (after submit).
  /// Multi-tier fallback guarantees the solutions screen never gets stuck loading.
  Future<(List<QuestionModel>, Map<String, String>)> solutions(
    String attemptId,
    String testId,
  ) async {
    final cleanAttemptId = attemptId.trim();
    final isUuid = RegExp(
      r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
    ).hasMatch(cleanAttemptId);

    // Why the server gave no solutions, shown when nothing else has an answer key.
    AttemptFailure? serverFailure;

    // Tier 1: Authoritative server RPC for valid UUID attempts with active auth session
    if (isUuid && supabaseClient != null && const AuthRepository().session != null) {
      try {
        final rows = await _call(
          // A hung request ends in an error with Try again, not an endless spinner.
          () => _db
              .rpc('get_attempt_solutions', params: {'p_attempt_id': cleanAttemptId})
              .timeout(const Duration(seconds: 25)),
        );
        if (rows is List && rows.isNotEmpty) {
          final list = <Map<String, dynamic>>[];
          for (final item in rows) {
            if (item is Map) {
              list.add(item.map((k, v) => MapEntry(k.toString(), v)));
            }
          }
          if (list.isNotEmpty) {
            return (
              [
                for (final (i, r) in list.indexed)
                  _question(r, testId, i, withAnswers: true),
              ],
              {
                for (final r in list)
                  if (r['selectedOption'] != null || r['selected_option'] != null)
                    r['id'].toString():
                        (r['selectedOption'] ?? r['selected_option']).toString(),
              },
            );
          }
        }
      } on AttemptFailure catch (e) {
        serverFailure = e;
      } catch (_) {}
    }

    // Tier 2: Check LocalStorageService for this attempt's saved questions & answers
    final saved = LocalStorageService.getSavedAttempt(cleanAttemptId);
    final savedAnswers = <String, String>{};
    if (saved != null) {
      final rawAnswers = saved['user_answers'];
      if (rawAnswers is Map) {
        for (final e in rawAnswers.entries) {
          savedAnswers[e.key.toString()] = e.value.toString();
        }
      }
      final rawQuestions = saved['questions'];
      if (rawQuestions is List && rawQuestions.isNotEmpty) {
        final loaded = <QuestionModel>[];
        for (final qJson in rawQuestions) {
          if (qJson is Map<String, dynamic>) {
            loaded.add(QuestionModel.fromJson(qJson));
          } else if (qJson is Map) {
            loaded.add(QuestionModel.fromJson(
              qJson.map((k, v) => MapEntry(k.toString(), v)),
            ));
          }
        }
        // The copy saved at submit time comes from the exam questions, which
        // carry no answer key. Showing it would be a View Answer page with no
        // correct answers, so only a copy that has the key is used.
        if (loaded.isNotEmpty &&
            loaded.any((q) => q.options.any((o) => o.isCorrect))) {
          return (loaded, savedAnswers);
        }
      }
    }

    // The exam questions have no answer key either, so there is nothing
    // further to fall back on: say why the server refused.
    throw serverFailure ?? const AttemptFailure('Could not load solutions.');
  }

  /// The student's finished server attempts, newest first.
  Future<List<Map<String, dynamic>>> history() async {
    if (const AuthRepository().session == null || supabaseClient == null) {
      return const [];
    }
    final uid = _db.auth.currentUser!.id;
    final rows = await _db
        .from('test_attempts')
        .select(
          'id, test_id, score, total_marks, accuracy, correct_count, '
          'wrong_count, skipped_count, time_spent_seconds, end_time, '
          'created_at, rank, percentile, tests(title)',
        )
        .eq('user_id', uid)
        .eq('status', 'completed')
        .order('created_at', ascending: false)
        .limit(200);
    return [
      for (final r in rows)
        {
          'id': r['id'].toString(),
          'source': 'server',
          'test_id': r['test_id'],
          'test_title': (r['tests'] as Map?)?['title'] ?? 'Test',
          'score': _num(r['score']),
          'total_marks': _num(r['total_marks']),
          'percentage': (_num(r['total_marks']) ?? 0) > 0
              ? (_num(r['score'])! / _num(r['total_marks'])! * 100)
              : 0,
          'accuracy': _num(r['accuracy']),
          'correct_count': r['correct_count'],
          'wrong_count': r['wrong_count'],
          'skipped_count': r['skipped_count'],
          'time_spent_seconds': r['time_spent_seconds'],
          'completed_at': r['end_time'] ?? r['created_at'],
          if (_int(r['rank']) != null) 'rank': _int(r['rank']),
          if (_num(r['percentile']) != null)
            'percentile': _num(r['percentile']),
        },
    ];
  }

  /// Maps one question row from get_student_exam_questions / get_attempt_solutions.
  @visibleForTesting
  static QuestionModel questionFromRow(
    Map<String, dynamic> r,
    String testId,
    int index, {
    required bool withAnswers,
  }) => _question(r, testId, index, withAnswers: withAnswers);

  /// A question from `get_my_bookmarks`, with its answer key.
  static QuestionModel savedQuestionFromRow(Map<String, dynamic> row) =>
      _question(row, '', 0, withAnswers: true);

  static QuestionModel _question(
    Map<String, dynamic> r,
    String testId,
    int index, {
    required bool withAnswers,
  }) {
    final english = r['questionText']?.toString() ??
        r['question_text']?.toString() ??
        r['text_english']?.toString() ??
        '';
    final bengali = r['questionBengaliText']?.toString() ??
        r['question_bengali_text']?.toString() ??
        r['text_bengali']?.toString();
    final correct = r['correctOption']?.toString() ??
        r['correct_option']?.toString();
    return QuestionModel(
      id: (r['id'] ?? r['question_id'] ?? 'q_$index').toString(),
      testId: testId,
      questionNumber: (r['questionOrder'] as num?)?.toInt() ??
          (r['question_order'] as num?)?.toInt() ??
          (r['question_number'] as num?)?.toInt() ??
          index + 1,
      textEnglish: english,
      textBengali: (bengali == null || bengali.trim().isEmpty)
          ? english
          : bengali,
      // Option ids are the letters the server grades ("A".."D").
      options: [
        for (final l in const ['A', 'B', 'C', 'D'])
          OptionModel(
            id: l,
            label: l,
            text: r['option$l']?.toString() ??
                r['option_${l.toLowerCase()}']?.toString() ??
                '',
            isCorrect: withAnswers && correct != null && correct.trim().toUpperCase() == l,
            imageUrl: _optionImage(r, l),
          ),
      ],
      explanationEnglish: r['explanation']?.toString() ??
          r['explanation_english']?.toString(),
      explanationBengali: r['explanationBengali']?.toString() ??
          r['explanation_bengali']?.toString(),
      marks: _num(r['marks']) ?? _num(r['default_marks']) ?? _num(r['marksAwarded']) ?? 1.0,
      negativeMarks: _num(r['negativeMarks']) ?? _num(r['negative_marks']) ?? _num(r['default_negative_marks']) ?? 0.0,
      subjectName: r['subjectName']?.toString() ??
          r['subject_name']?.toString() ??
          r['subject']?.toString(),
      imageUrl: _questionImage(r),
    );
  }

  /// Question image URL from the RPC row (imageUrl / image_url), or null.
  static String? _questionImage(Map<String, dynamic> r) {
    final v = (r['imageUrl'] ?? r['image_url'])?.toString().trim();
    return (v == null || v.isEmpty) ? null : v;
  }

  /// Option image URL from the RPC row (optionAImageUrl..optionDImageUrl), or null.
  static String? _optionImage(Map<String, dynamic> r, String l) {
    final v = (r['option${l}ImageUrl'] ?? r['option_${l.toLowerCase()}_image_url'])
        ?.toString()
        .trim();
    return (v == null || v.isEmpty) ? null : v;
  }

  static double? _num(Object? v) =>
      v is num ? v.toDouble() : double.tryParse(v?.toString() ?? '');
  static int? _int(Object? v) =>
      v is num ? v.toInt() : int.tryParse(v?.toString() ?? '');

  /// A request that hangs on a bad connection fails after this long, so the
  /// student sees an error and can retry rather than wait on a spinner.
  static const _requestTimeout = Duration(seconds: 30);

  static Future<Object?> _call(Future<Object?> Function() run) async {
    try {
      return await run().timeout(_requestTimeout);
    } on PostgrestException catch (e) {
      throw AttemptFailure(_friendly(e));
    } catch (e) {
      if (e is AttemptFailure) rethrow;
      throw const AttemptFailure(
        'Could not reach the server. Check your internet and try again.',
      );
    }
  }

  static String _friendly(PostgrestException e) {
    final m = e.message.toLowerCase();
    if (e.code == '40302' || m.contains('contest window')) {
      return 'এই Live Test-এর উত্তর ও ব্যাখ্যা Live Test শেষ হওয়ার পরে দেখা যাবে।';
    }
    if (e.code == '40301' || m.contains('only available after test submission')) {
      return 'টেস্ট জমা দেওয়ার পরে উত্তর দেখা যাবে।';
    }
    if (e.code == '40300' || m.contains('pro pass')) {
      return 'This test is part of PracticeKoro Pro. Upgrade to unlock it.';
    }
    if (e.code == '40400' || m.contains('not found')) {
      return 'This test is not available right now.';
    }
    if (e.code == '40100' || m.contains('authentication')) {
      return 'Please log in again to continue.';
    }
    return e.message;
  }
}

class ServerAttempt {
  final String id;
  final DateTime startedAt;
  final int durationMinutes;

  const ServerAttempt({
    required this.id,
    required this.startedAt,
    required this.durationMinutes,
  });

  /// Seconds left on the server clock (a resumed attempt keeps its time).
  int secondsLeft(DateTime now) =>
      durationMinutes * 60 - now.difference(startedAt).inSeconds;
}

class AttemptFailure implements Exception {
  final String message;
  const AttemptFailure(this.message);
  @override
  String toString() => message;
}
