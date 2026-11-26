import 'dart:developer' as developer;
import 'dart:math';
import 'dart:ui';

import 'package:bluebubbles/utils/logger/logger.dart';
import 'package:flutter/scheduler.dart';

/// Logs frames that take noticeably longer than one display refresh.
///
/// Diagnostic for stutter (e.g. right after a send). Each slow frame is logged
/// with its UI-thread (build) and raster-thread time, which tells the two
/// kinds of jank apart: a long build means Dart work on the UI thread (and,
/// with the merged platform/UI thread, the Android main thread too); a long
/// raster means drawing was expensive (blurs, clips, shader compilation).
///
/// Flutter hands timings over in batches, so one log line covers a batch.
/// The wall-clock time printed per frame is derived from the timeline clock
/// and is approximate (within a few ms); use it to line frames up with the
/// other log lines around it.
class JankMonitor {
  JankMonitor._();

  static bool _started = false;

  /// Frames slower than this many refresh intervals are logged.
  static const double _budgetMultiple = 2.0;

  /// Never log frames faster than this, whatever the refresh rate.
  static const Duration _minThreshold = Duration(milliseconds: 20);

  /// Cap on per-frame detail in one line; the count covers the rest.
  static const int _maxDetailed = 6;

  static void start() {
    if (_started) return;
    _started = true;
    SchedulerBinding.instance.addTimingsCallback(_onTimings);
  }

  static Duration get _threshold {
    double refresh = 60;
    try {
      final displays = PlatformDispatcher.instance.displays;
      if (displays.isNotEmpty && displays.first.refreshRate > 0) {
        refresh = displays.first.refreshRate;
      }
    } catch (_) {}
    final budgetUs = (1e6 / refresh * _budgetMultiple).round();
    return Duration(microseconds: max(budgetUs, _minThreshold.inMicroseconds));
  }

  static void _onTimings(List<FrameTiming> timings) {
    final threshold = _threshold;
    final slow = timings.where((t) => t.totalSpan > threshold).toList();
    if (slow.isEmpty) return;

    // Map the timeline clock (which FrameTiming uses) onto wall time.
    final nowWall = DateTime.now().toUtc();
    final nowTimeline = developer.Timeline.now;

    String describe(FrameTiming t) {
      final startUs = t.timestampInMicroseconds(FramePhase.vsyncStart);
      final wall = nowWall.subtract(Duration(microseconds: nowTimeline - startUs));
      final hms = wall.toIso8601String().substring(11, 23);
      return '~$hms total=${t.totalSpan.inMilliseconds}ms '
          'build=${t.buildDuration.inMilliseconds}ms '
          'raster=${t.rasterDuration.inMilliseconds}ms '
          'vsyncWait=${t.vsyncOverhead.inMilliseconds}ms';
    }

    final worst = slow.reduce((a, b) => a.totalSpan >= b.totalSpan ? a : b);
    final details = slow.take(_maxDetailed).map(describe).join(' | ');
    Logger.info(
      '${slow.length}/${timings.length} slow frames (>${threshold.inMilliseconds}ms), '
      'worst ${worst.totalSpan.inMilliseconds}ms: $details',
      tag: 'Jank',
    );
  }
}
