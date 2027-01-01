import '../datasources/local_storage.dart';
import 'attempt_repository.dart';
import 'auth_repository.dart';

/// Keeps the saved questions on this phone in step with the student's account.
///
/// Bookmarks used to live on the phone only, so logging out (which clears the
/// phone for the next account) or changing phone lost them all. The phone copy
/// is still what the screens read; this copies changes to the `bookmarks` table
/// and brings back the ones the account already has. Every call is best effort:
/// without a connection the phone copy works as before.
class BookmarkRepository {
  const BookmarkRepository();

  static const _timeout = Duration(seconds: 10);

  String? get _userId => const AuthRepository().session == null
      ? null
      : supabaseClient?.auth.currentUser?.id;

  /// Records on the server that [questionId] was saved or removed.
  Future<void> setOnServer(String questionId, {required bool saved}) async {
    final db = supabaseClient;
    final userId = _userId;
    if (db == null || userId == null) return;
    try {
      if (saved) {
        await db
            .from('bookmarks')
            .insert({'user_id': userId, 'question_id': questionId})
            .timeout(_timeout);
      } else {
        await db
            .from('bookmarks')
            .delete()
            .eq('user_id', userId)
            .eq('question_id', questionId)
            .timeout(_timeout);
      }
    } catch (_) {
      // Already saved (unique key), offline, or not a server question.
    }
  }

  /// Brings the account's bookmarks onto this phone, and the first time for an
  /// account copies the phone's existing ones up. Returns true when the phone
  /// copy changed.
  Future<bool> sync() async {
    final db = supabaseClient;
    final userId = _userId;
    if (db == null || userId == null) return false;
    final List<Map<String, dynamic>> rows;
    try {
      final res = await db.rpc('get_my_bookmarks').timeout(_timeout);
      rows = ((res as List?) ?? const []).cast<Map<String, dynamic>>();
    } catch (_) {
      return false;
    }

    final onServer = <String>{};
    final local = LocalStorageService.getBookmarks().toSet();
    var changed = false;
    for (final row in rows) {
      final id = row['question_id']?.toString();
      if (id == null || id.isEmpty) continue;
      onServer.add(id);
      // The server sends the question only once its answer may be shown.
      final question = row['questions'];
      if (local.contains(id) || question is! Map<String, dynamic>) continue;
      await LocalStorageService.saveQuestion(
        id,
        AttemptRepository.savedQuestionFromRow(question).toJson(),
      );
      changed = true;
    }

    // Bookmarks made before this sync existed are on the phone only. They are
    // copied up once; after that a bookmark missing on the server was removed
    // on another device and is not sent back.
    if (!LocalStorageService.bookmarksBackedUp(userId)) {
      for (final id in local.difference(onServer)) {
        await setOnServer(id, saved: true);
      }
      await LocalStorageService.markBookmarksBackedUp(userId);
    }
    return changed;
  }
}
