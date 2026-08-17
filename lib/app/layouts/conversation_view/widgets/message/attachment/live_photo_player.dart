import 'dart:async';

import 'package:bluebubbles/app/wrappers/stateful_boilerplate.dart';
import 'package:bluebubbles/database/models.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:get/get.dart';
import 'package:universal_html/html.dart' as html;

enum _LiveFetchState { idle, loading, ready, error }

/// Wraps a static Live Photo image ([stillChild]) with tap-to-play (bubble) or
/// press-and-hold-to-play (fullscreen) video playback of the paired Live Photo
/// video, plus a "LIVE" badge.
///
/// Never autoplays and never prefetches: the paired video is only downloaded
/// (and the [Player] only created) the first time the user actually triggers
/// playback.
class LivePhotoPlayer extends StatefulWidget {
  const LivePhotoPlayer({
    super.key,
    required this.attachment,
    required this.stillChild,
    this.holdToPlay = false,
    this.isCurrentPage = true,
    this.badgeAlignment = Alignment.topRight,
    this.controller,
  });

  final Attachment attachment;
  final Widget stillChild;

  /// The chat's existing [ConversationViewController], when the caller
  /// already has one in scope (e.g. threaded down from
  /// `attachment_holder.dart`'s `controller.cvController`). When provided,
  /// this is used instead of deriving one via [cvc], so this widget never
  /// `Get.put()`s a fresh, undisposed controller for a chat that isn't the
  /// currently-open one.
  final ConversationViewController? controller;

  /// false: bubble-style tap-to-play-once on the badge.
  /// true: fullscreen-style press-and-hold-to-play on the badge.
  final bool holdToPlay;

  /// For paged (fullscreen) usage: whether this is the currently visible page.
  /// When this flips from true to false while playing, playback stops. Bubble
  /// usage (not paged) can leave this at its default of true.
  final bool isCurrentPage;

  final AlignmentGeometry badgeAlignment;

  @override
  State<LivePhotoPlayer> createState() => _LivePhotoPlayerState();
}

class _LivePhotoPlayerState extends OptimizedState<LivePhotoPlayer> {
  Attachment get attachment => widget.attachment;

  String get _cacheKey => "${attachment.guid}_live";

  // The paired video's controller is stored on the owning chat's
  // ConversationViewController (same map + same dispose path regular video
  // attachments already use), so it's reachable and torn down consistently
  // whether this widget is showing in the chat bubble or the fullscreen
  // viewer. If the attachment isn't linked to a chat (shouldn't normally
  // happen for a rendered message attachment, but guard anyway), fall back to
  // a controller owned solely by this widget.
  ConversationViewController? get _cvController {
    if (widget.controller != null) return widget.controller;
    final chat = attachment.message.target?.chat.target;
    if (chat == null) return null;
    return cvc(chat);
  }

  VideoController? _localController;

  VideoController? get _controller {
    final cv = _cvController;
    return cv != null ? cv.videoPlayers[_cacheKey] : _localController;
  }

  set _controller(VideoController? c) {
    final cv = _cvController;
    if (cv != null) {
      if (c == null) {
        cv.videoPlayers.remove(_cacheKey);
      } else {
        cv.videoPlayers[_cacheKey] = c;
      }
    } else {
      _localController = c;
    }
  }

  _LiveFetchState fetchState = _LiveFetchState.idle;
  bool playing = false;
  bool _hasListener = false;
  StreamSubscription<bool>? _completedSub;

  @override
  void didUpdateWidget(covariant LivePhotoPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isCurrentPage && !widget.isCurrentPage && playing) {
      _stop();
    }
  }

  @override
  void dispose() {
    _completedSub?.cancel();
    // Stop playback on whichever controller is actually active — local or
    // shared — before the disposal branch below, which only ever tears down
    // the local one. Without this, dispose()-ing a widget mid-playback on
    // the shared, chat-cached controller left it silently playing on.
    if (playing) {
      _controller?.player.pause();
      _controller?.player.seek(Duration.zero);
    }
    // Only dispose a controller nothing else references. The shared,
    // chat-cached controller is owned and disposed by
    // ConversationViewController.onClose(), matching how regular video
    // attachments already behave.
    if (_localController != null) {
      _localController!.player.dispose();
    }
    if (playing) {
      as.unregisterLivePhotoPlaying(attachment.guid!);
    }
    super.dispose();
  }

  Future<void> _ensureController() async {
    if (_controller != null) return;
    final vc = VideoController(Player());
    await vc.player.setPlaylistMode(PlaylistMode.none);
    await vc.player.setVolume(0);
    _controller = vc;
  }

  Future<void> _startPlay() async {
    if (!ss.settings.playLivePhotos.value) return;
    if (fetchState == _LiveFetchState.loading || playing) return;
    if (ss.settings.highPerfMode.value) return;

    if (ss.settings.onlyWifiDownload.value) {
      final status = await Connectivity().checkConnectivity();
      if (!status.contains(ConnectivityResult.wifi)) {
        showSnackbar("Live Photo", "Live Photo playback is paused while on cellular (Wi-Fi only downloads is enabled)");
        return;
      }
    }

    setState(() => fetchState = _LiveFetchState.loading);
    try {
      final file = await as.fetchLivePhotoDeduped(attachment);
      if (!mounted) return;
      if (file == null) {
        setState(() => fetchState = _LiveFetchState.error);
        return;
      }

      if (!mounted) return;
      await _ensureController();
      if (!mounted) {
        // dispose() may have already run while _ensureController() was still
        // awaiting internally (Player() creation / setPlaylistMode /
        // setVolume) — its `_controller = vc` assignment only happens after
        // those awaits, i.e. after dispose() already looked at (and found
        // null) _localController. If a local (non-shared) player was
        // created here, nothing else will ever dispose it, so do it now.
        if (_localController != null) {
          _localController!.player.dispose();
          _localController = null;
        }
        return;
      }
      final controller = _controller!;

      if (!_hasListener) {
        _completedSub = controller.player.stream.completed.listen((completed) async {
          if (!completed) return;
          await controller.player.pause();
          await controller.player.seek(Duration.zero);
          as.unregisterLivePhotoPlaying(attachment.guid!);
          if (mounted) setState(() => playing = false);
        });
        _hasListener = true;
      }

      late final Media media;
      if (kIsWeb || file.path == null) {
        final blob = html.Blob([file.bytes]);
        media = Media(html.Url.createObjectUrlFromBlob(blob));
      } else {
        media = Media(file.path!);
      }
      await controller.player.open(media, play: false);
      await controller.player.seek(Duration.zero);

      as.registerLivePhotoPlaying(attachment.guid!, _stop);
      if (widget.holdToPlay) HapticFeedback.mediumImpact();
      await controller.player.play();

      if (!mounted) return;
      setState(() {
        fetchState = _LiveFetchState.ready;
        playing = true;
      });
    } catch (_) {
      if (mounted) setState(() => fetchState = _LiveFetchState.error);
    }
  }

  void _stop() {
    final controller = _controller;
    controller?.player.pause();
    controller?.player.seek(Duration.zero);
    as.unregisterLivePhotoPlaying(attachment.guid!);
    if (mounted) setState(() => playing = false);
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    return Stack(
      alignment: Alignment.center,
      children: [
        widget.stillChild,
        if (playing && controller != null)
          Positioned.fill(
            child: Video(controller: controller, controls: null),
          ),
        Positioned(
          top: 10,
          right: widget.badgeAlignment == Alignment.topRight ? 10 : null,
          left: widget.badgeAlignment == Alignment.topLeft ? 10 : null,
          child: _LiveBadge(
            state: fetchState,
            onTap: !widget.holdToPlay ? _startPlay : null,
            onHoldStart: widget.holdToPlay ? (_) => _startPlay() : null,
            onHoldEnd: widget.holdToPlay ? (_) => _stop() : null,
          ),
        ),
      ],
    );
  }
}

class _LiveBadge extends StatelessWidget {
  const _LiveBadge({
    required this.state,
    this.onTap,
    this.onHoldStart,
    this.onHoldEnd,
  });

  final _LiveFetchState state;
  final VoidCallback? onTap;
  final ValueChanged<LongPressStartDetails>? onHoldStart;
  final ValueChanged<LongPressEndDetails>? onHoldEnd;

  @override
  Widget build(BuildContext context) {
    return Obx(() => _build(context));
  }

  Widget _build(BuildContext context) {
    final settingDisabled = !ss.settings.playLivePhotos.value;
    final disabled = settingDisabled || ss.settings.highPerfMode.value;
    final iOS = ss.settings.skin.value == Skins.iOS;

    Widget icon;
    if (state == _LiveFetchState.loading) {
      icon = const SizedBox(
        width: 14,
        height: 14,
        child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
      );
    } else if (state == _LiveFetchState.error) {
      // Both of these are already used elsewhere in this codebase (attachment_holder.dart),
      // so they're known-safe against the pinned cupertino_icons/Flutter Icons versions.
      icon = Icon(iOS ? CupertinoIcons.arrow_clockwise : Icons.refresh, color: Colors.white, size: 16);
    } else {
      // Also already used elsewhere in this codebase (image_viewer.dart, details_menu_action.dart).
      // Not varied by `playing` state since a verified "filled" counterpart for the iOS glyph
      // isn't confirmed to exist in the pinned cupertino_icons version.
      icon = Icon(
        iOS ? CupertinoIcons.smallcircle_circle : Icons.motion_photos_on_outlined,
        color: Colors.white,
        size: 16,
      );
    }

    final badge = Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: Colors.black.withOpacity(0.4),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          icon,
          const SizedBox(width: 4),
          const Text("LIVE", style: TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.w600)),
        ],
      ),
    );

    if (disabled) {
      return Opacity(
        opacity: 0.6,
        child: GestureDetector(
          onTap: () => showSnackbar("Live Photo", settingDisabled
              ? "Live Photo playback is disabled in settings"
              : "Live Photo playback is disabled while High Performance Mode is on"),
          behavior: HitTestBehavior.opaque,
          child: badge,
        ),
      );
    }

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      onLongPressStart: onHoldStart,
      onLongPressEnd: onHoldEnd,
      child: badge,
    );
  }
}
