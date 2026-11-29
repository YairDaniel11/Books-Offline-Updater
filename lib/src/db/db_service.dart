import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../services/repo_service.dart' show DownloadCancelled, githubRepo;
import '../services/disk_space.dart';
import '../services/drive_kind.dart';
import '../services/fast_download.dart';
import '../services/write_behind.dart';
import '../services/native_sha256.dart';
import '../services/net_errors.dart';
import 'db_manifest.dart';
import 'zstd_stream.dart';

/// כתובת קבועה של המניפסט העדכני (release בשם `db`). הקבצים עצמם ב-`db-v<N>`.
const dbManifestUrl = 'https://github.com/$githubRepo/releases/download/db/manifest.json';

/// צעדי עדכון בין גרסאות עוקבות: release נפרד שלא נמחק (db-steps).
const stepsManifestUrl = 'https://github.com/$githubRepo/releases/download/db-steps/steps-manifest.json';

const stepsFileName = 'steps-manifest.json';
const stepsSigFileName = 'steps-manifest.json.sig';
const manifestFileName = 'manifest.json';
const manifestSigFileName = 'manifest.json.sig';

/// מניפסט שאומת (חתימה + library_id).
class DbRelease {
  DbRelease(this.manifestBytes, this.signature, this.manifest);
  final Uint8List manifestBytes;
  final String signature;
  final DbManifest manifest;
}

class StepsRelease {
  StepsRelease(this.manifestBytes, this.signature, this.manifest);
  final Uint8List manifestBytes;
  final String signature;
  final StepsManifest manifest;
}

class DbException implements Exception {
  DbException(this.message);
  final String message;
  @override
  String toString() => message;
}

enum LocalDbState {
  /// כבר הגרסה העדכנית.
  current,

  /// גרסה ישנה שיש לה קובץ עדכון.
  hasDelta,

  /// גרסה לא מוכרת (או ישנה מדי): נדרש המסד המלא.
  unknown,
}

class LocalDbInfo {
  LocalDbInfo(this.sha256, this.state, {this.version, this.delta, this.updates});
  final String sha256;
  final LocalDbState state;

  /// גרסת המסד המקומי, כשזוהתה לפי קובץ עדכון.
  final int? version;
  final DbArtifact? delta;

  /// הקבצים שיש להחיל לפי הסדר כדי להגיע לגרסה העדכנית: קובץ עדכון אחד, או שרשרת צעדים.
  final List<DbArtifact>? updates;
}

typedef ProgressCallback = void Function(int done, int? total, String detail);

class DbService {
  DbService() {
    _client = createHttpClient()
      ..connectionTimeout = const Duration(seconds: 15)
      ..userAgent = 'books-offline-update'
      ..autoUncompress = false;
  }

  late final HttpClient _client;

  void close() => _client.close(force: true);

  // ─── מניפסט ───────────────────────────────────────────────────────

  DbRelease _verify(Uint8List bytes, String sig) {
    if (!verifyManifestSignature(bytes, sig)) {
      throw DbException('לא ניתן לוודא שהקבצים מהמאגר המקורי, ולכן לא ייעשה בהם שימוש.');
    }
    final m = DbManifest.parse(bytes);
    if (m.libraryId != dbLibraryId) throw DbException('הקבצים שייכים למסד אחר (${m.libraryId})');
    return DbRelease(bytes, sig, m);
  }

  Future<Uint8List> _getBytes(String url) async {
    final req = await _client.getUrl(Uri.parse(url));
    final res = await req.close().timeout(const Duration(seconds: 30));
    await ensureOk(res);
    final b = BytesBuilder();
    await for (final c in res.timeout(const Duration(seconds: 30))) {
      b.add(c);
    }
    return b.takeBytes();
  }

  Future<DbRelease> fetchRemote() async {
    try {
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final bytes = await _getBytes('$dbManifestUrl?t=$stamp');
      final sig = utf8.decode(await _getBytes('$dbManifestUrl.sig?t=$stamp'));
      return _verify(bytes, sig);
    } on DbException {
      rethrow;
    } on DbManifestException catch (e) {
      throw DbException(e.message);
    } catch (e) {
      throw DbException('לא ניתן לבדוק את גרסת המסד. ${friendlyNetError(e)}');
    }
  }

  StepsRelease _verifySteps(Uint8List bytes, String sig) {
    if (!verifyManifestSignature(bytes, sig)) throw DbException('צעדי העדכון לא אומתו כמקוריים');
    final m = StepsManifest.parse(bytes);
    if (m.libraryId != dbLibraryId) throw DbException('צעדי העדכון שייכים למסד אחר');
    return StepsRelease(bytes, sig, m);
  }

  /// צעדי העדכון ברשת. `null` כשאין כאלה או שאי אפשר לקרוא אותם: אז פשוט אין שרשרת.
  Future<StepsRelease?> fetchSteps() async {
    try {
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final bytes = await _getBytes('$stepsManifestUrl?t=$stamp');
      final sig = utf8.decode(await _getBytes('$stepsManifestUrl.sig?t=$stamp'));
      return _verifySteps(bytes, sig);
    } catch (_) {
      return null;
    }
  }

  Future<StepsRelease?> readMirrorSteps(String dir) async {
    final mf = File(p.join(dir, stepsFileName));
    final sf = File(p.join(dir, stepsSigFileName));
    if (!await mf.exists() || !await sf.exists()) return null;
    try {
      return _verifySteps(await mf.readAsBytes(), await sf.readAsString());
    } catch (_) {
      return null;
    }
  }

  /// קורא מניפסט מתיקיית מראה; `null` אם אין בה כזה.
  Future<DbRelease?> readMirror(String dir) async {
    final mf = File(p.join(dir, manifestFileName));
    final sf = File(p.join(dir, manifestSigFileName));
    if (!await mf.exists() || !await sf.exists()) return null;
    try {
      return _verify(await mf.readAsBytes(), await sf.readAsString());
    } on DbManifestException catch (e) {
      throw DbException(e.message);
    }
  }

  // ─── קבצים ────────────────────────────────────────────────────────

  static String partPath(String dir, DbPart part) => p.join(dir, part.fileName);

  /// כמה מחלקי [a] כבר שלמים (לפי גודל) בתיקיית המראה.
  static ({int present, int total}) partsStatus(DbArtifact a, String dir) {
    var present = 0;
    for (final part in a.parts) {
      final f = File(partPath(dir, part));
      if (f.existsSync() && f.lengthSync() == part.size) present++;
    }
    return (present: present, total: a.parts.length);
  }

  static bool isComplete(DbArtifact a, String dir) {
    final s = partsStatus(a, dir);
    return s.present == s.total;
  }

  /// שם קובץ המסד הגולמי (לא דחוס) בתיקיית המראה: נגזר מה-SHA-256 של המסד, כך שאי אפשר לטעות בגרסה.
  static String rawDbFileName(DbArtifact a) => '$dbLibraryId-${a.sha256.substring(0, 12)}.db';

  /// קובץ מסד גולמי בתיקיית המראה שגודלו תואם למסד המלא (האימות המלא נעשה בהתקנה), או `null`.
  static File? rawFullFile(DbArtifact a, String dir) {
    if (a.isDelta) return null;
    final f = File(p.join(dir, rawDbFileName(a)));
    try {
      return f.existsSync() && f.lengthSync() == a.size ? f : null;
    } catch (_) {
      return null;
    }
  }

  /// המסד המלא זמין בתיקייה: בחלקים (דחוס/לא דחוס) או כקובץ מסד גולמי.
  static bool fullAvailable(DbArtifact a, String dir) => isComplete(a, dir) || rawFullFile(a, dir) != null;

  /// ייצוג של קובץ מסד גולמי כ"חלק יחיד לא דחוס", כדי לעבור את אותו מסלול אימות והתקנה.
  static DbArtifact _rawAsArtifact(DbArtifact a) => DbArtifact(
        compression: 'none',
        size: a.size,
        sha256: a.sha256,
        parts: [DbPart(url: 'https://raw.local/${rawDbFileName(a)}', size: a.size, sha256: a.sha256)],
      );

  /// הודעה ידידותית לשגיאת כתיבה/העתקה לכונן חיצוני.
  static String friendlyCopyError(Object e) {
    if (e is DbException) return e.message;
    if (e is FileSystemException) {
      final code = e.osError?.errorCode;
      final t = e.toString();
      if (code == 112 || code == 28 || t.contains('No space left') || t.contains('not enough space')) {
        return 'אין מספיק מקום פנוי בדיסק און קי. פנו מקום או בחרו כונן אחר.';
      }
      if (const {2, 3, 6, 21, 55, 59, 121, 1117, 1167}.contains(code)) {
        return 'הכונן לא זמין. ייתכן שהדיסק און קי הוצא. חברו אותו שוב ונסו שוב.';
      }
      if (code == 5 || code == 13 || code == 19 || code == 30 || code == 1 || t.contains('denied')) {
        return 'אי אפשר לכתוב בתיקייה שנבחרה (ייתכן שהכונן מוגן מפני כתיבה). בחרו תיקייה אחרת.';
      }
      return 'ההעתקה נכשלה: ${e.message}';
    }
    return 'ההעתקה נכשלה: $e';
  }

  /// מעתיק מסד גולמי מעודכן לתיקיית מראה ביעד ([destDir]) ויוצר שם מניפסט חתום, כך שההתקנה במחשב השני
  /// (העתקה מהכונן) תזהה אותו. כותב לשם זמני, מאמת SHA-256 ורק אז משנה שם. קובץ זהה שכבר שם לא נכתב מחדש.
  /// המניפסט נכתב אחרון.
  Future<void> copyRawDb(
    DbRelease release,
    String srcPath,
    String destDir, {
    required ProgressCallback onProgress,
    required bool Function() isCancelled,
  }) async {
    final a = release.manifest.full;
    final name = rawDbFileName(a);
    final dest = File(p.join(destDir, name));
    final tmp = File('${dest.path}.part');
    final src = File(srcPath);
    if (!await src.exists()) throw DbException('קובץ המסד לא נמצא: $srcPath');
    if (await src.length() != a.size) throw DbException('קובץ המסד אינו תואם לגרסה העדכנית.');
    try {
      await Directory(destDir).create(recursive: true);
      var have = false;
      if (await dest.exists()) {
        if (await dest.length() == a.size &&
            await sha256File(dest.path,
                    onProgress: (d, t) => onProgress(d, t, 'בודק את הקובץ שכבר בכונן'), isCancelled: isCancelled) ==
                a.sha256) {
          have = true;
        }
      }
      if (!have) {
        final total = a.size * 2;
        var done = 0;
        final out = tmp.openWrite();
        try {
          await for (final c in src.openRead()) {
            if (isCancelled()) throw DownloadCancelled();
            out.add(c);
            done += c.length;
            onProgress(done, total, 'מעתיק את המסד');
          }
          await out.flush();
        } finally {
          await out.close();
        }
        final sha = await sha256File(
          tmp.path,
          onProgress: (d, t) => onProgress(a.size + d, total, 'בודק שההעתקה תקינה'),
          isCancelled: isCancelled,
        );
        if (sha != a.sha256) throw DbException('ההעתקה לא עברה בדיקת תקינות. נסו שוב, או בחרו כונן אחר.');
        if (await dest.exists()) await dest.delete();
        await tmp.rename(dest.path);
      }
      await _writeAtomic(File(p.join(destDir, manifestFileName)), release.manifestBytes);
      await _writeAtomic(File(p.join(destDir, manifestSigFileName)), utf8.encode(release.signature));
    } finally {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
    }
  }

  static Future<String> sha256OfFile(
    String path, {
    void Function(int done, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    return sha256File(path, onProgress: onProgress, isCancelled: isCancelled);
  }

  /// מוריד חלק לתיקיית המראה: ממשיך מהמקום שנעצר, מאמת sha256 וממיר שם רק אחרי אימות מלא.
  Future<void> _downloadPart(
    DbPart part,
    String dir, {
    required void Function(int bytes) onBytes,
    required bool Function() isCancelled,
    void Function(int done, int total)? onVerify,
  }) async {
    final target = File(partPath(dir, part));
    final tmp = File('${target.path}.part');
    if (await target.exists()) {
      if (await target.length() == part.size &&
          await sha256OfFile(target.path, onProgress: onVerify, isCancelled: isCancelled) == part.sha256) {
        onBytes(part.size);
        return;
      }
      await target.delete();
    }
    Object? lastError;
    var counted = 0;
    for (var attempt = 0; attempt < 4; attempt++) {
      if (isCancelled()) throw DownloadCancelled();
      try {
        // כמה חיבורים מקבילים, עם המשכה ממה שכבר ירד. המונה מסונכרן לבתים שבדיסק בפועל
        // (הכתיבה ממתינה לדיסק, כך שמול כונן נייד איטי התצוגה לא מקדימה את מה שנכתב).
        await fastDownload(
          _client,
          part.url,
          tmp.path,
          knownSize: part.size,
          onProgress: (have, _) {
            onBytes(have - counted);
            counted = have;
          },
          isCancelled: isCancelled,
        );
        if (await tmp.length() == part.size &&
            await sha256OfFile(tmp.path, onProgress: onVerify, isCancelled: isCancelled) == part.sha256) {
          await tmp.rename(target.path);
          return;
        }
        await discardPartial(tmp.path);
        onBytes(-counted);
        counted = 0;
        throw DbException('בדיקת תקינות הקובץ נכשלה');
      } on DownloadCancelled {
        rethrow;
      } catch (e) {
        lastError = e;
        if (isFinalNetFailure(e)) break; // הקובץ החלקי נשמר, ואין טעם לנסות שוב מיד
        await Future<void>.delayed(Duration(seconds: 2 * (attempt + 1)));
      }
    }
    throw DbException('ההורדה של ${part.fileName} נכשלה. ${friendlyNetError(lastError!)}');
  }

  /// מוריד את כל חלקי [artifacts] לתיקיית המראה, ושומר ליד זה את המניפסט החתום.
  Future<void> download(
    DbRelease release,
    List<DbArtifact> artifacts,
    String dir, {
    required ProgressCallback onProgress,
    required bool Function() isCancelled,
    StepsRelease? steps,
  }) async {
    await Directory(dir).create(recursive: true);
    final parts = [for (final a in artifacts) ...a.parts];
    final total = parts.fold<int>(0, (a, b) => a + b.size);
    if (isRemovableDrive(dir)) {
      await _downloadToDrive(parts, dir, total, onProgress, isCancelled);
    } else {
      var done = 0;
      for (final part in parts) {
        await _downloadPart(
          part,
          dir,
          onBytes: (n) {
            done += n;
            onProgress(done, total, part.fileName);
          },
          onVerify: (d, t) => onProgress(d, t, 'בודק תקינות: ${part.fileName}'),
          isCancelled: isCancelled,
        );
      }
    }
    // המניפסט נשמר אחרון: מראה עם מניפסט תמיד מצביעה על קבצים שלמים.
    await _writeAtomic(File(p.join(dir, manifestFileName)), release.manifestBytes);
    await _writeAtomic(File(p.join(dir, manifestSigFileName)), utf8.encode(release.signature));
    if (steps != null) {
      await _writeAtomic(File(p.join(dir, stepsFileName)), steps.manifestBytes);
      await _writeAtomic(File(p.join(dir, stepsSigFileName)), utf8.encode(steps.signature));
    }
    await _cleanOrphans(dir, release.manifest, steps?.manifest ?? (await readMirrorSteps(dir))?.manifest);
  }

  /// כמה חלקים יורדים במקביל כשהיעד הוא כונן נשלף.
  static const driveParallel = 3;
  static bool _sweptSpill = false;

  /// הורדה לכונן נשלף בשיטה של העדכון האופליין של אוצריא ([WriteBehindPool]): כונן USB איטי
  /// כותב מהר רק רצף ארוך לקובץ אחד. כל כתיבה נשמרת קודם בקובץ זמני בדיסק המקומי וחוזרת מיד,
  /// וכותב יחיד מעביר לכונן קובץ אחד עד סופו בגושים של 1MiB - כבר תוך כדי ההורדה.
  /// כך כמה חלקים יורדים במקביל בלי שהרשת תחכה לכונן, והכונן לא קופץ בין קבצים.
  Future<void> _downloadToDrive(
    List<DbPart> parts,
    String dir,
    int total,
    ProgressCallback onProgress,
    bool Function() isCancelled,
  ) async {
    if (!_sweptSpill) {
      _sweptSpill = true;
      WriteBehindPool.sweepStaleSpill(); // שאריות של ריצה שקרסה
    }
    // כמו באוצריא: הקבצים הזמניים מקבלים עד חצי מהמקום הפנוי בדיסק המקומי, ולא יותר מ-4GiB.
    const cap = 4 * 1024 * 1024 * 1024;
    final free = await freeDiskSpace(p.join(Directory.systemTemp.path, 'x'));
    final half = free == null ? cap ~/ 4 : free ~/ 2;
    final pool = WriteBehindPool(maxPendingBytes: half < cap ? half : cap);

    Object? error;
    StackTrace? errorStack;
    var dropped = false;
    // בעצירה (או בכשל של חלק אחר) מה שעוד לא נכתב לכונן נזרק, כדי לא לחכות לו דקות.
    // מה שכבר בכונן נשאר תחילית תקינה, וההורדה הבאה ממשיכה ממנה.
    bool stop() {
      final s = error != null || isCancelled();
      if (s && !dropped) {
        dropped = true;
        pool.abandonPending();
      }
      return s;
    }

    var done = 0;
    var next = 0;
    Future<void> worker() async {
      while (error == null && next < parts.length) {
        final part = parts[next++];
        try {
          await _downloadPart(
            part,
            dir,
            onBytes: (n) {
              done += n;
              onProgress(done, total, part.fileName);
            },
            onVerify: (d, t) => onProgress(done, total, 'בודק תקינות: ${part.fileName}'),
            isCancelled: stop,
          );
        } catch (e, st) {
          if (error == null) {
            error = e;
            errorStack = st;
          }
          stop();
        }
      }
    }

    await pool.runZoned(
      () => Future.wait([for (var i = 0; i < math.min(driveParallel, parts.length); i++) worker()]),
      shouldWrap: (path) => p.isWithin(dir, path),
    );
    if (error != null) Error.throwWithStackTrace(error!, errorStack!);
  }

  Future<void> _writeAtomic(File f, List<int> bytes) async {
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsBytes(bytes, flush: true);
    await tmp.rename(f.path);
  }

  /// מוחק מהמראה קבצי גרסאות קודמות שאינם מופיעים במניפסט הנוכחי (רק קבצים שהתוכנה יצרה).
  Future<void> _cleanOrphans(String dir, DbManifest m, StepsManifest? steps) async {
    final keep = <String>{
      for (final a in [m.full, ...m.deltas, ...?steps?.steps]) ...a.parts.map((e) => e.fileName),
    };
    try {
      await for (final e in Directory(dir).list()) {
        if (e is! File) continue;
        final n = p.basename(e.path);
        if (n.startsWith('$dbLibraryId-') && (n.contains('.db') && !keep.contains(n))) {
          await e.delete();
        }
      }
    } catch (_) {}
  }

  // ─── מסד מקומי ────────────────────────────────────────────────────

  Future<LocalDbInfo> inspectLocalDb(
    DbManifest m,
    String path, {
    void Function(int done, int total)? onProgress,
    bool Function()? isCancelled,
    String? knownSha,
    StepsManifest? steps,
    bool Function(List<DbArtifact> chain)? chainIsWorthIt,
  }) async {
    final sha = knownSha ?? await sha256OfFile(path, onProgress: onProgress, isCancelled: isCancelled);
    if (sha == m.full.sha256) return LocalDbInfo(sha, LocalDbState.current, version: m.version);
    final d = m.deltaForSha(sha);
    if (d != null) return LocalDbInfo(sha, LocalDbState.hasDelta, version: d.fromVersion, delta: d, updates: [d]);
    final chain = steps?.chainFromSha(sha, m.full.sha256);
    if (chain != null && chain.isNotEmpty && (chainIsWorthIt?.call(chain) ?? true)) {
      return LocalDbInfo(sha, LocalDbState.hasDelta, version: chain.first.fromVersion, updates: chain);
    }
    return LocalDbInfo(sha, LocalDbState.unknown);
  }

  /// בונה את המסד היעד מתוך תיקיית המראה. [delta] (אם הועבר) מוחל על המסד הקיים ב-[target];
  /// אחרת מחולץ המסד המלא. הקובץ היעד מוחלף רק אחרי שה-SHA-256 של התוצאה אומת.
  Future<void> install(
    DbArtifact artifact,
    String mirrorDir,
    String target, {
    required ProgressCallback onProgress,
    required bool Function() isCancelled,
  }) async {
    // מסד מלא שקיים בתיקייה כקובץ גולמי (הועתק לדיסק און קי): מותקן באותו מסלול, עם אותן בדיקות SHA-256.
    if (!artifact.isDelta && !isComplete(artifact, mirrorDir) && rawFullFile(artifact, mirrorDir) != null) {
      artifact = _rawAsArtifact(artifact);
    }
    final sources = [for (final part in artifact.parts) partPath(mirrorDir, part)];
    for (final part in artifact.parts) {
      final f = File(partPath(mirrorDir, part));
      if (!await f.exists() || await f.length() != part.size) {
        throw DbException('בתיקיית המראה חסר או חלקי הקובץ ${part.fileName}');
      }
    }
    // אימות תקינות החלקים לפני הפענוח (העתקה בדיסק און קי עלולה להשחית) — רק בקובצי עדכון, שהם קטנים.
    // במסד המלא זו הייתה קריאה שנייה של כל הקובץ מהכונן; ה-SHA-256 של התוצאה, שנבדק לפני ההחלפה,
    // כבר תופס כל פגם, והמסד הקיים לא משתנה עד שהבדיקה עוברת.
    if (artifact.isDelta) {
      final total = artifact.downloadSize;
      var base = 0;
      for (final part in artifact.parts) {
        final sha = await sha256OfFile(
          partPath(mirrorDir, part),
          onProgress: (d, _) => onProgress(base + d, total, 'בודק את הקבצים בכונן: ${part.fileName}'),
          isCancelled: isCancelled,
        );
        if (sha != part.sha256) throw DbException('הקובץ ${part.fileName} פגום. יש להוריד או להעתיק אותו מחדש.');
        base += part.size;
      }
    }

    final tmpPath = '$target.new';
    final old = File('$target.old');
    try {
      await Directory(p.dirname(target)).create(recursive: true);
      final ZstdResult r;
      if (artifact.compression == 'none') {
        r = await _concat(sources, tmpPath, onProgress, isCancelled);
      } else {
        r = await zstdDecompressFiles(
          sources,
          tmpPath,
          prefixPath: artifact.isDelta ? target : null,
          onProgress: (d, t) => onProgress(d, t, artifact.isDelta ? 'מחיל את העדכון' : 'מחלץ את המסד'),
          isCancelled: isCancelled,
        );
      }
      if (isCancelled()) throw DownloadCancelled();
      if (r.size != artifact.size || r.sha256 != artifact.sha256) {
        throw DbException(
          artifact.isDelta
              ? 'התוצאה לא עברה בדיקת תקינות. המסד הקיים לא שונה.'
              : 'המסד שחולץ לא עבר בדיקת תקינות, כנראה כי הקובץ בכונן פגום. המסד הקיים לא שונה. '
                    'הורידו אותו מחדש במחשב המחובר.',
        );
      }
      onProgress(1, 1, 'מחליף את הקובץ');
      final t = File(tmpPath);
      final dest = File(target);
      final hadOld = await dest.exists();
      if (hadOld) {
        if (await old.exists()) await old.delete();
        try {
          await dest.rename(old.path);
        } on FileSystemException {
          throw DbException('לא ניתן להחליף את הקובץ. ייתכן שאוצריא או Word (תוסף "כלי קודש") פתוחים ומשתמשים בו. סגרו אותם ונסו שוב.');
        }
      }
      try {
        await t.rename(target);
      } catch (_) {
        if (hadOld) await old.rename(target);
        rethrow;
      }
      if (hadOld) await old.delete();
      await deleteStaleSidecars(target);
    } finally {
      final t = File(tmpPath);
      if (await t.exists()) await t.delete();
    }
  }

  /// אחרי החלפת המסד מוחקים את קובצי העזר הישנים של SQLite שלידו (`-wal`, `-shm`, `-journal`):
  /// אחרת SQLite עלול להחיל אותם על המסד החדש. נקרא רק אחרי החלפה שהצליחה (כלומר הקובץ לא היה נעול).
  static Future<List<String>> deleteStaleSidecars(String dbPath) async {
    final deleted = <String>[];
    for (final suffix in const ['-wal', '-shm', '-journal']) {
      final f = File('$dbPath$suffix');
      try {
        if (await f.exists()) {
          await f.delete();
          deleted.add(f.path);
        }
      } catch (_) {}
    }
    return deleted;
  }

  static const _sqliteHeader = 'SQLite format 3\u0000';

  /// האם הקובץ נראה כמסד SQLite: כותרת "SQLite format 3\0". קובץ שחסר או ריק נחשב תקין (ייווצר מסד חדש).
  static Future<bool> looksLikeSqlite(String path) async {
    final f = File(path);
    if (!await f.exists()) return true;
    final len = await f.length();
    if (len == 0) return true;
    if (len < _sqliteHeader.length) return false;
    RandomAccessFile? raf;
    try {
      raf = await f.open();
      final head = await raf.read(_sqliteHeader.length);
      return String.fromCharCodes(head) == _sqliteHeader;
    } finally {
      await raf?.close();
    }
  }

  /// כמה מקום פנוי דרוש בכונן של היעד: החלקים שעוד צריך להוריד, ואת התוצאה (`.new`) לצד הקובץ הקיים.
  /// בשרשרת צעדים הצעדים מוחלים בזה אחר זה, ולכן נספר הגדול שבהם. מרווח קטן לתקורה.
  static int requiredBytes(List<DbArtifact> artifacts, {int bytesToDownload = 0}) {
    var biggest = 0;
    for (final a in artifacts) {
      if (a.size > biggest) biggest = a.size;
    }
    return bytesToDownload + biggest + 64 * 1024 * 1024;
  }

  /// התאוששות מהפסקה (קריסה, כיבוי) בין "יעד ← .old" ל-".new ← יעד" בהחלפת המסד:
  /// אם אין קובץ יעד אבל יש `.old`, מחזירים אותו. מנקים גם `.new` שנשאר.
  ///
  /// הגנה מפני תהליך אחר שכותב עכשיו: `.new` שנכתב ב-[liveWindow] האחרונות נחשב חי, ואז לא נוגעים בכלום
  /// (לא מוחקים אותו וגם לא מחזירים `.old`, כי ייתכן שההחלפה באמצע). המופע היחיד של התוכנה כבר מונע
  /// מצב כזה בין שני עותקים שלה, וזו שכבת הגנה נוספת.
  static Future<void> recoverInterrupted(String target, {Duration liveWindow = const Duration(minutes: 2)}) async {
    try {
      final nw = File('$target.new');
      final hasNew = await nw.exists();
      if (hasNew && DateTime.now().difference((await nw.stat()).modified) < liveWindow) return;
      final old = File('$target.old');
      if (!await File(target).exists() && await old.exists()) await old.rename(target);
      if (hasNew) await nw.delete();
    } catch (_) {}
  }

  Future<ZstdResult> _concat(
    List<String> sources,
    String dest,
    ProgressCallback onProgress,
    bool Function() isCancelled,
  ) async {
    final out = File(dest).openWrite();
    final sink = _DigestCollector();
    final h = sha256.startChunkedConversion(sink);
    var size = 0;
    try {
      for (final s in sources) {
        await for (final c in File(s).openRead()) {
          if (isCancelled()) throw DownloadCancelled();
          out.add(c);
          h.add(c);
          size += c.length;
        }
      }
      await out.flush();
    } finally {
      await out.close();
      h.close();
    }
    return ZstdResult(size, sink.value.toString());
  }
}

class _DigestCollector implements Sink<Digest> {
  late Digest value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}
