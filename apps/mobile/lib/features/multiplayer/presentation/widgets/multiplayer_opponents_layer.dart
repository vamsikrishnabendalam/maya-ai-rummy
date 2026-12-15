import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import '../../../auth/models/avatar_catalog.dart';
import '../../../game/providers/table_theme_provider.dart';
import '../../models/table_models.dart';

/// Where one opponent sits, in canvas coordinates (1754x896 on desktop and
/// tablet, 1024x491 on phones in landscape).
class MultiplayerSeatPosition {
  final double? left;
  final double? right;
  final double? centerX;
  final double top; // pod top (legacy; pods are now anchored by podBottom)
  final double avatarTop; // seated avatar top in chair
  final double avatarHeight; // seated avatar height
  final bool isCenter;

  /// Chair painted in the backdrop: crown (top of the backrest), table rim
  /// in front of it and backrest width. Used to seat photo badges.
  final double chairTop;
  final double rimY;
  final double chairWidth;

  const MultiplayerSeatPosition({
    this.left,
    this.right,
    this.centerX,
    required this.top,
    this.avatarTop = 130,
    this.avatarHeight = 320,
    this.isCenter = false,
    this.chairTop = 0,
    this.rimY = 0,
    this.chairWidth = 0,
  });

  /// Bottom edge of the seated avatar (it fades out over the table rim).
  double get avatarBottom => avatarTop + avatarHeight;

  /// The status pod sits directly above the avatar's head.
  double get podBottom => avatarTop + avatarHeight * 0.06;
}

/// One chair as painted in a backdrop image, in that image's pixels.
class _Chair {
  final double cx; // backrest centre
  final double crown; // top of the backrest
  final double width; // backrest width
  final double rim; // table rim in front of the chair
  const _Chair(this.cx, this.crown, this.width, this.rim);
}

/// The chairs of one backdrop image and how that image is fitted to the
/// canvas (see [MultiplayerTableArt], which paints it with the same fit).
class _ChairSet {
  final double imageWidth;
  final double imageHeight;
  final bool cover; // BoxFit.cover when true, BoxFit.fill otherwise
  final Map<int, List<_Chair>> chairs;
  const _ChairSet(this.imageWidth, this.imageHeight, this.cover, this.chairs);
}

// Measured from assets/images/multiplayer_bg_{n}p.webp (1755x896).
const _royalDesktop = _ChairSet(1755, 896, true, {
  2: [_Chair(877, 280, 300, 462)],
  3: [_Chair(527, 295, 285, 462), _Chair(1237, 295, 285, 462)],
  4: [_Chair(190, 330, 230, 505), _Chair(880, 310, 260, 470), _Chair(1575, 330, 235, 505)],
  5: [_Chair(155, 335, 235, 560), _Chair(650, 320, 260, 515), _Chair(1103, 320, 260, 515), _Chair(1605, 335, 240, 560)],
  6: [_Chair(125, 360, 220, 575), _Chair(480, 345, 220, 520), _Chair(877, 340, 235, 520), _Chair(1277, 345, 225, 520), _Chair(1630, 360, 225, 575)],
});

// Measured from assets/images/multiplayer_mobile_bg_{n}p.webp (1756x895).
const _royalMobile = _ChairSet(1756, 895, true, {
  2: [_Chair(878, 263, 270, 433)],
  3: [_Chair(565, 316, 252, 462), _Chair(1202, 316, 254, 462)],
  4: [_Chair(337, 275, 205, 435), _Chair(877, 262, 245, 405), _Chair(1430, 280, 210, 435)],
  5: [_Chair(255, 345, 190, 520), _Chair(662, 325, 225, 500), _Chair(1103, 325, 225, 500), _Chair(1525, 345, 200, 520)],
  6: [_Chair(187, 340, 205, 530), _Chair(515, 330, 220, 500), _Chair(868, 325, 215, 500), _Chair(1213, 330, 225, 500), _Chair(1557, 340, 215, 530)],
});

// Measured from assets/images/classic_felt_{n}p.webp (~1755x896).
const _classicDesktop = _ChairSet(1755, 896, false, {
  2: [_Chair(877, 320, 307, 459)],
  3: [_Chair(529, 324, 289, 466), _Chair(1231, 324, 289, 466)],
  4: [_Chair(189, 363, 242, 498), _Chair(879, 345, 275, 474), _Chair(1574, 363, 244, 498)],
  5: [_Chair(151, 375, 236, 562), _Chair(647, 367, 252, 521), _Chair(1108, 367, 254, 521), _Chair(1603, 375, 236, 562)],
  6: [_Chair(133, 405, 225, 590), _Chair(482, 383, 225, 525), _Chair(876, 383, 238, 525), _Chair(1272, 383, 225, 525), _Chair(1624, 405, 222, 590)],
});

// Measured from assets/images/classic_felt_mobile_{n}p.webp (1228x589).
const _classicMobile = _ChairSet(1228, 589, false, {
  2: [_Chair(608, 200, 188, 285)],
  3: [_Chair(389, 219, 175, 305), _Chair(838, 219, 173, 305)],
  4: [_Chair(227, 201, 143, 287), _Chair(606, 196, 156, 266), _Chair(988, 201, 143, 287)],
  5: [_Chair(178, 246, 136, 344), _Chair(465, 243, 151, 332), _Chair(767, 243, 151, 332), _Chair(1066, 246, 135, 344)],
  6: [_Chair(125, 255, 150, 365), _Chair(358, 248, 155, 333), _Chair(611, 243, 158, 333), _Chair(858, 248, 160, 333), _Chair(1102, 255, 150, 365)],
});

/// Paints the table backdrop for [players] inside the canvas, with the fit
/// the seat positions assume, so avatars stay in their chairs on every
/// screen shape. Put it first in the canvas Stack.
class MultiplayerTableArt extends StatelessWidget {
  const MultiplayerTableArt({
    super.key,
    required this.players,
    required this.theme,
    this.isMobile = false,
  });

  final int players;
  final RummyTableTheme theme;
  final bool isMobile;

  @override
  Widget build(BuildContext context) {
    final set = MultiplayerOpponentsLayer._chairSet(theme, isMobile);
    return IgnorePointer(
      child: Image.asset(
        theme.backdrop(players: players, mobileLandscape: isMobile),
        fit: set.cover ? BoxFit.cover : BoxFit.fill,
        gaplessPlayback: true,
        filterQuality: FilterQuality.medium,
        excludeFromSemantics: true,
        errorBuilder: (_, __, ___) => const SizedBox.shrink(),
      ),
    );
  }
}

/// Extensible layer that arranges opponent player pods and seated avatars around the table based on active player capacity.
class MultiplayerOpponentsLayer extends StatelessWidget {
  final int maxPlayers;
  final List<TablePlayer> opponents;
  final String currentTurnPlayerId;
  final String dealerPlayerId;
  final int remainingTurnSeconds;
  final void Function(TablePlayer)? onOpponentTap;
  final bool isMobile;
  final RummyTableTheme theme;

  /// Voice chat: who is talking, and who this player has silenced.
  final Set<String> speakingUids;
  final Set<String> voiceMutedUids;

  const MultiplayerOpponentsLayer({
    super.key,
    required this.maxPlayers,
    required this.opponents,
    required this.currentTurnPlayerId,
    required this.dealerPlayerId,
    required this.remainingTurnSeconds,
    this.onOpponentTap,
    this.isMobile = false,
    this.theme = RummyTableTheme.royalHall,
    this.speakingUids = const {},
    this.voiceMutedUids = const {},
  });

  static const double desktopCanvasWidth = 1754;
  static const double desktopCanvasHeight = 896;
  static const double mobileCanvasWidth = 1024;
  static const double mobileCanvasHeight = 491;

  static _ChairSet _chairSet(RummyTableTheme theme, bool isMobile) {
    final classic = theme == RummyTableTheme.classicFelt;
    if (isMobile) return classic ? _classicMobile : _royalMobile;
    return classic ? _classicDesktop : _royalDesktop;
  }

  /// Seats for a table of [capacity] players, mapped from the chairs painted
  /// in that table's backdrop into canvas coordinates.
  static List<MultiplayerSeatPosition> _seats(
    int capacity, {
    required bool isMobile,
    required RummyTableTheme theme,
  }) {
    final set = _chairSet(theme, isMobile);
    final cw = isMobile ? mobileCanvasWidth : desktopCanvasWidth;
    final ch = isMobile ? mobileCanvasHeight : desktopCanvasHeight;
    double sx, sy, ox, oy;
    if (set.cover) {
      final s = math.max(cw / set.imageWidth, ch / set.imageHeight);
      sx = s;
      sy = s;
      ox = (cw - set.imageWidth * s) / 2;
      oy = (ch - set.imageHeight * s) / 2;
    } else {
      sx = cw / set.imageWidth;
      sy = ch / set.imageHeight;
      ox = 0;
      oy = 0;
    }
    final chairs = set.chairs[capacity.clamp(2, 6)]!;
    return [
      for (final c in chairs)
        () {
          final cx = ox + c.cx * sx;
          final crown = oy + c.crown * sy;
          final rim = oy + c.rim * sy;
          final width = c.width * sx;
          // A seated figure is about as wide as the backrest; its lower edge
          // fades out just over the table rim.
          final height = width * 1.05;
          final avatarTop = rim + height * 0.06 - height;
          return MultiplayerSeatPosition(
            centerX: cx,
            top: avatarTop - (isMobile ? 30 : 46),
            avatarTop: avatarTop,
            avatarHeight: height,
            isCenter: (cx - cw / 2).abs() < cw * 0.02,
            chairTop: crown,
            rimY: rim,
            chairWidth: width,
          );
        }(),
    ];
  }

  /// Seat coordinates for desktop/tablet (1754x896 reference canvas).
  static List<MultiplayerSeatPosition> getPositionsForPlayerCount(int capacity,
          {RummyTableTheme theme = RummyTableTheme.royalHall}) =>
      _seats(capacity, isMobile: false, theme: theme);

  /// Seat coordinates for phones in landscape (1024x491 reference canvas).
  static List<MultiplayerSeatPosition> getMobilePositionsForPlayerCount(
          int capacity,
          {RummyTableTheme theme = RummyTableTheme.royalHall}) =>
      _seats(capacity, isMobile: true, theme: theme);

  @override
  Widget build(BuildContext context) {
    if (opponents.isEmpty) return const SizedBox.shrink();

    final positions = isMobile
        ? getMobilePositionsForPlayerCount(maxPlayers, theme: theme)
        : getPositionsForPlayerCount(maxPlayers, theme: theme);

    return Stack(
      clipBehavior: Clip.none,
      children: [
        // 1. First layer: Seated Avatars in their respective chairs (only for joined players!)
        for (int i = 0; i < opponents.length && i < positions.length; i++) ...[
          _buildSeatedAvatar(
            position: positions[i],
            player: opponents[i],
            isCurrentTurn: opponents[i].uid == currentTurnPlayerId,
          ),
        ],

        // 2. Second layer: Floating Status Pods above avatars' heads
        for (int i = 0; i < opponents.length && i < positions.length; i++) ...[
          _buildPositionedPod(
            position: positions[i],
            player: opponents[i],
          ),
        ],
      ],
    );
  }

  Widget _buildSeatedAvatar({
    required MultiplayerSeatPosition position,
    required TablePlayer player,
    required bool isCurrentTurn,
  }) {
    final photoURL = player.photoURL;
    final isCustom = AvatarCatalog.isCustomPhoto(photoURL);

    Widget avatarWidget;
    if (isCustom) {
      // Luxury circular badge seated in the velvet chair backrest
      ImageProvider? imgProvider;
      if (photoURL.startsWith('data:image')) {
        try {
          final b64 = photoURL.split(',').last;
          imgProvider = MemoryImage(base64Decode(b64));
        } catch (_) {}
      } else if (photoURL.startsWith('http')) {
        imgProvider = NetworkImage(photoURL);
      }

      final badgeSize = _badgeSize(position);

      avatarWidget = Container(
        width: badgeSize,
        height: badgeSize,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: const LinearGradient(
            colors: [Color(0xFF2A0845), Color(0xFF6441A5)],
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
          ),
          border: Border.all(
            color: isCurrentTurn ? const Color(0xFFF2CA50) : const Color(0xFFD4AF37),
            width: isCurrentTurn ? 2.5 : 1.5,
          ),
          boxShadow: [
            BoxShadow(
              color: isCurrentTurn
                  ? const Color(0xFFF2CA50).withValues(alpha: 0.6)
                  : Colors.black.withValues(alpha: 0.5),
              blurRadius: isCurrentTurn ? 16 : 8,
              spreadRadius: isCurrentTurn ? 2 : 1,
            ),
          ],
        ),
        child: Padding(
          padding: const EdgeInsets.all(4),
          child: ClipOval(
            child: imgProvider != null
                ? Image(
                    image: imgProvider,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => Center(
                      child: Text(
                        player.displayName.isNotEmpty ? player.displayName[0].toUpperCase() : '?',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: badgeSize * 0.35,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  )
                : Center(
                    child: Text(
                      player.displayName.isNotEmpty ? player.displayName[0].toUpperCase() : '?',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: badgeSize * 0.35,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
          ),
        ),
      );
    } else {
      // Preset transparent cutout avatar seated in velvet chair
      final assetPath = AvatarCatalog.getFullAssetPath(photoURL);

      avatarWidget = ShaderMask(
        shaderCallback: (bounds) {
          return const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            stops: [0.0, 0.75, 0.98],
            colors: [Colors.white, Colors.white, Colors.transparent],
          ).createShader(bounds);
        },
        blendMode: BlendMode.dstIn,
        child: Image.asset(
          assetPath,
          height: position.avatarHeight,
          fit: BoxFit.contain,
          filterQuality: FilterQuality.medium,
          gaplessPlayback: true,
          errorBuilder: (_, __, ___) => Image.asset(
            AvatarCatalog.defaultAvatar.assetPath,
            height: position.avatarHeight,
            fit: BoxFit.contain,
          ),
        ),
      );
    }

    final double xAnchor = position.centerX ?? (position.left ?? 0);

    return Positioned(
      top: isCustom ? _badgeTop(position) : position.avatarTop,
      left: xAnchor,
      child: FractionalTranslation(
        translation: const Offset(-0.5, 0),
        child: avatarWidget,
      ),
    );
  }

  /// Photo badges sit on the backrest, centred between its crown and the rim.
  double _badgeSize(MultiplayerSeatPosition p) => p.chairWidth > 0
      ? p.chairWidth * 0.62
      : (p.avatarHeight * 0.52).clamp(isMobile ? 55.0 : 100.0, isMobile ? 90.0 : 150.0);

  double _badgeTop(MultiplayerSeatPosition p) => p.chairWidth > 0
      ? (p.chairTop + p.rimY) / 2 - _badgeSize(p) / 2
      : p.avatarTop;

  Widget _buildPositionedPod({
    required MultiplayerSeatPosition position,
    required TablePlayer player,
  }) {
    final isCurrentTurn = player.uid == currentTurnPlayerId;
    final isDealer = player.uid == dealerPlayerId;

    final pod = MultiplayerOpponentPod(
      player: player,
      isCurrentTurn: isCurrentTurn,
      isDealer: isDealer,
      remainingTurnSeconds: remainingTurnSeconds,
      onTap: onOpponentTap != null ? () => onOpponentTap!(player) : null,
      isMobile: isMobile,
      isSpeaking: speakingUids.contains(player.uid),
      isVoiceMuted: voiceMutedUids.contains(player.uid),
    );

    // Centred over the seated avatar, its bottom edge just above the head,
    // so the name always sits on its own player whatever the pod's height.
    final canvasHeight = isMobile ? mobileCanvasHeight : desktopCanvasHeight;
    final podBottom = AvatarCatalog.isCustomPhoto(player.photoURL)
        ? _badgeTop(position) - 4
        : position.podBottom;
    final double? xAnchor = position.centerX ?? position.left;
    if (xAnchor != null) {
      return Positioned(
        bottom: canvasHeight - podBottom,
        left: xAnchor,
        child: FractionalTranslation(
          translation: const Offset(-0.5, 0),
          child: pod,
        ),
      );
    }

    return Positioned(
      top: position.top,
      left: position.left,
      right: position.right,
      child: pod,
    );
  }
}

/// A luxury floating status pill representing an opponent player at the multiplayer table.
class MultiplayerOpponentPod extends StatefulWidget {
  final TablePlayer player;
  final bool isCurrentTurn;
  final bool isDealer;
  final int remainingTurnSeconds;
  final VoidCallback? onTap;
  final bool isMobile;

  /// Talking in the table voice chat right now.
  final bool isSpeaking;

  /// Silenced by this player in the voice chat.
  final bool isVoiceMuted;

  const MultiplayerOpponentPod({
    super.key,
    required this.player,
    required this.isCurrentTurn,
    required this.isDealer,
    required this.remainingTurnSeconds,
    this.onTap,
    this.isMobile = false,
    this.isSpeaking = false,
    this.isVoiceMuted = false,
  });

  @override
  State<MultiplayerOpponentPod> createState() => _MultiplayerOpponentPodState();
}

class _MultiplayerOpponentPodState extends State<MultiplayerOpponentPod>
    with SingleTickerProviderStateMixin {
  late AnimationController _pulseController;

  @override
  void initState() {
    super.initState();
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1400),
    )..repeat(reverse: true);
  }

  @override
  void dispose() {
    _pulseController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final player = widget.player;
    final isDropped = player.status == 'DROPPED';
    final isEliminated = player.status == 'ELIMINATED';
    final isDeclared = player.status == 'DECLARED';
    final isOffline = !player.connected;
    final isMobile = widget.isMobile;

    return AnimatedBuilder(
      animation: _pulseController,
      builder: (context, child) {
        final glowFactor = widget.isCurrentTurn ? _pulseController.value : 0.0;

        return InkWell(
          onTap: widget.onTap,
          borderRadius: BorderRadius.circular(20),
          child: Container(
            padding: EdgeInsets.symmetric(
              horizontal: isMobile ? 7 : 12,
              vertical: isMobile ? 3 : 5,
            ),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: widget.isCurrentTurn
                    ? [const Color(0xEE2A123F), const Color(0xEE160724)]
                    : [const Color(0xEE140A22), const Color(0xEE090412)],
              ),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(
                color: widget.isCurrentTurn
                    ? Color.lerp(
                        const Color(0xFFF2CA50),
                        const Color(0xFFFFE082),
                        glowFactor,
                      )!
                    : const Color(0x55D4AF37),
                width: widget.isCurrentTurn ? 1.8 : 1.0,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.6),
                  blurRadius: isMobile ? 5 : 8,
                  offset: const Offset(0, 2),
                ),
                if (widget.isSpeaking && !widget.isVoiceMuted)
                  const BoxShadow(
                    color: Color(0xAA34D399),
                    blurRadius: 12,
                    spreadRadius: 2,
                  ),
                if (widget.isCurrentTurn)
                  BoxShadow(
                    color: const Color(0xFFF2CA50).withValues(alpha: 0.35 + 0.25 * glowFactor),
                    blurRadius: 10 + 4 * glowFactor,
                    spreadRadius: 1 + glowFactor,
                  ),
              ],
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                // 1. Dealer Badge 'D'
                if (widget.isDealer) ...[
                  Container(
                    width: isMobile ? 14 : 18,
                    height: isMobile ? 14 : 18,
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        colors: [Color(0xFFF2CA50), Color(0xFFD4AF37)],
                      ),
                      shape: BoxShape.circle,
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black45,
                          blurRadius: 3,
                        ),
                      ],
                    ),
                    child: Center(
                      child: Text(
                        'D',
                        style: TextStyle(
                          fontSize: isMobile ? 8.5 : 10,
                          fontWeight: FontWeight.w900,
                          color: const Color(0xFF241A00),
                        ),
                      ),
                    ),
                  ),
                  SizedBox(width: isMobile ? 4 : 6),
                ],

                // 2. Opponent Initial / Avatar Circle
                Container(
                  width: isMobile ? 18 : 22,
                  height: isMobile ? 18 : 22,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: LinearGradient(
                      colors: widget.isCurrentTurn
                          ? [const Color(0xFF8B5CF6), const Color(0xFF6D28D9)]
                          : [const Color(0xFF334155), const Color(0xFF1E293B)],
                    ),
                    border: Border.all(
                      color: widget.isCurrentTurn
                          ? const Color(0xFFF2CA50)
                          : Colors.white24,
                      width: 1.0,
                    ),
                  ),
                  child: ClipOval(
                    child: Builder(
                      builder: (context) {
                        ImageProvider? iconImg;
                        if (player.photoURL.isNotEmpty) {
                          if (AvatarCatalog.isCustomPhoto(player.photoURL)) {
                            if (player.photoURL.startsWith('data:image')) {
                              try {
                                final b64 = player.photoURL.split(',').last;
                                iconImg = MemoryImage(base64Decode(b64));
                              } catch (_) {}
                            } else if (player.photoURL.startsWith('http')) {
                              iconImg = NetworkImage(player.photoURL);
                            }
                          } else {
                            iconImg = AssetImage(AvatarCatalog.getThumbAssetPath(player.photoURL));
                          }
                        }
                        if (iconImg != null) {
                          return Image(image: iconImg, fit: BoxFit.cover);
                        }
                        return Center(
                          child: Text(
                            player.displayName.isNotEmpty
                                ? player.displayName[0].toUpperCase()
                                : 'P',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: isMobile ? 9.5 : 11,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ),
                SizedBox(width: isMobile ? 4 : 6),

                // 3. Opponent Display Name
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: isMobile ? 78 : 110),
                  child: Text(
                    widget.isCurrentTurn ? '👑 ${player.displayName}' : player.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: GoogleFonts.outfit(
                      color: widget.isCurrentTurn ? const Color(0xFFFDE68A) : Colors.white,
                      fontSize: isMobile ? 10.5 : 13,
                      fontWeight: widget.isCurrentTurn ? FontWeight.w800 : FontWeight.w600,
                      letterSpacing: 0.3,
                    ),
                  ),
                ),

                if (player.isHost) ...[
                  const SizedBox(width: 3),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 1),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF59E0B).withValues(alpha: 0.25),
                      borderRadius: BorderRadius.circular(3),
                    ),
                    child: Text(
                      'HOST',
                      style: TextStyle(
                        color: const Color(0xFFFDE68A),
                        fontSize: isMobile ? 7 : 8,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                  ),
                ],

                SizedBox(width: isMobile ? 5 : 8),

                // Voice chat: talking, or silenced by me.
                if (widget.isVoiceMuted || widget.isSpeaking) ...[
                  Icon(
                    widget.isVoiceMuted ? Icons.volume_off_rounded : Icons.graphic_eq_rounded,
                    size: isMobile ? 12 : 15,
                    color: widget.isVoiceMuted ? Colors.white54 : const Color(0xFF34D399),
                    semanticLabel: widget.isVoiceMuted ? 'muted' : 'talking',
                  ),
                  SizedBox(width: isMobile ? 4 : 6),
                ],

                // 4. Status or Card Count Badge
                if (isOffline)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                    decoration: BoxDecoration(
                      color: Colors.grey.shade800,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      'OFFLINE',
                      style: TextStyle(color: Colors.white60, fontSize: isMobile ? 8 : 9, fontWeight: FontWeight.bold),
                    ),
                  )
                else if (isEliminated)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                    decoration: BoxDecoration(
                      color: const Color(0xFFB91C1C),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      'OUT',
                      style: TextStyle(color: Colors.white, fontSize: isMobile ? 8 : 9, fontWeight: FontWeight.bold),
                    ),
                  )
                else if (isDropped)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                    decoration: BoxDecoration(
                      color: const Color(0xFFB45309),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      'DROPPED',
                      style: TextStyle(color: const Color(0xFFFEF08A), fontSize: isMobile ? 8 : 9, fontWeight: FontWeight.bold),
                    ),
                  )
                else if (isDeclared)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                    decoration: BoxDecoration(
                      color: const Color(0xFF047857),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      'DECLARED',
                      style: TextStyle(color: const Color(0xFFA7F3D0), fontSize: isMobile ? 8 : 9, fontWeight: FontWeight.bold),
                    ),
                  )
                else
                  // Standard Card Count Badge
                  Container(
                    padding: EdgeInsets.symmetric(horizontal: isMobile ? 5 : 7, vertical: isMobile ? 1.5 : 2),
                    decoration: BoxDecoration(
                      color: const Color(0xFF0F172A).withValues(alpha: 0.8),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: const Color(0x44D4AF37), width: 0.8),
                    ),
                    child: Text(
                      '${player.cardCount} 🂠',
                      style: TextStyle(
                        color: const Color(0xFFE2E8F0),
                        fontSize: isMobile ? 9 : 10.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),

                // 5. Active Turn Countdown Timer Badge
                if (widget.isCurrentTurn && !isDropped && !isEliminated) ...[
                  SizedBox(width: isMobile ? 4 : 6),
                  Container(
                    padding: EdgeInsets.symmetric(horizontal: isMobile ? 5 : 6, vertical: 1.5),
                    decoration: BoxDecoration(
                      color: const Color(0xFFB45309),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: const Color(0xFFF59E0B)),
                    ),
                    child: Text(
                      (widget.remainingTurnSeconds <= 0 ? '⏱️ ∞' : '⏱️ ${widget.remainingTurnSeconds}s'),
                      style: TextStyle(
                        color: const Color(0xFFFEF08A),
                        fontSize: isMobile ? 8.5 : 10,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}
