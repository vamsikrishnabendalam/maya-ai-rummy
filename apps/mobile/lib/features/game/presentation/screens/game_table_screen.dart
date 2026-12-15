import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart' hide Card;
import 'package:flutter/services.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:game_engine/game_engine.dart';

import 'package:go_router/go_router.dart';

import 'package:google_fonts/google_fonts.dart';

import '../../../../core/theme/app_colors.dart';

import '../../../auth/providers/auth_provider.dart';

import '../../../home/providers/home_provider.dart';

import '../../models/card_group.dart';

import '../../providers/game_provider.dart';

import '../../providers/game_ui_provider.dart';
import '../../../../core/widgets/turn_banner.dart';

import '../widgets/game_table_background.dart';
import '../widgets/table_theme_picker.dart';
import '../../providers/table_theme_provider.dart';

import '../widgets/opponent_panel.dart';

import '../widgets/card_widget.dart';

import '../widgets/card_back_widget.dart';

import '../widgets/discard_history_modal.dart';

import '../widgets/player_hand.dart';

import '../widgets/declaration_result_modal.dart';

import '../widgets/opponent_declaration_modal.dart';

import '../widgets/score_card_modal.dart';

import '../widgets/game_settings_modal.dart';

import '../widgets/game_logs_modal.dart';

import '../widgets/card_animation_layer.dart';

import '../widgets/royal_life_checklist_bar.dart';

import '../widgets/secret_joker_reveal_overlay.dart';

import '../../../../core/utils/responsive.dart';
import '../../../../core/ads/ads_service.dart';

/// The main game table screen — assembles all gameplay, manual discard,

/// grouping suggestions, declaration, settings, and tournament scorecard

/// with full Mobile Landscape and Portrait responsive support.

class GameTableScreen extends ConsumerStatefulWidget {
  const GameTableScreen({super.key});

  @override
  ConsumerState<GameTableScreen> createState() => _GameTableScreenState();
}

/// Owns the Maya session lifetime: deals when the table opens without a live
/// game, and suspends the clock and Maya when the table closes (exit button,
/// system back or route replacement), so nothing keeps playing unseen.
class _GameTableScreenState extends ConsumerState<GameTableScreen> {
  late final GameTableNotifier _game;
  late final GameUINotifier _ui;
  late final int _owner;

  @override
  void initState() {
    super.initState();
    _game = ref.read(gameTableProvider.notifier);
    _ui = ref.read(gameUIProvider.notifier);
    _owner = _game.attachScreen();
    if (_game.needsDeal) {
      Future.microtask(() {
        if (mounted && _game.needsDeal) _game.startNewGame();
      });
    }
  }

  @override
  void dispose() {
    // No-op if a newer table screen has already taken over the game.
    final stillOwner = _game.isScreenOwner(_owner);
    _game.suspend(owner: _owner);
    // Clear Maya's animations and overlays so they can't show elsewhere.
    Future.microtask(() {
      try {
        if (stillOwner && _game.isScreenOwner(_owner)) _ui.resetUI();
      } catch (_) {
        // Provider already disposed (app shutting down or test teardown).
      }
    });
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const _GameTableView();
}

class _GameTableView extends ConsumerWidget {
  const _GameTableView();

  static String _formatCoins(int amount) {
    return amount.toString().replaceAllMapped(
          RegExp(r'(\d{1,3})(?=(\d{3})+(?!\d))'),
          (Match m) => '${m[1]},',
        );
  }

  String _computeToastMessage({
    required bool isHumanTurn,
    required bool isDrawPhase,
    required bool isDiscardPhase,
    required bool isGameComplete,
    required bool hasSelectedCard,
    required bool isAwaitingDeclarationShow,
    required bool isWinningDeclaration,
    required bool isTournamentOver,
    int? currentRound,
  }) {
    if (isGameComplete) {
      if (isTournamentOver) {
        return 'Tournament completed! Tap New Tournament to play again.';
      }

      return 'Round ${currentRound ?? ''} completed! Tap Next Deal below to continue.';
    }

    if (isAwaitingDeclarationShow) {
      return 'Maya Bot declared show! Tap to view melds. Arrange & Declare your final hand.';
    }

    if (!isHumanTurn) return 'Maya Bot is thinking...';

    if (isDrawPhase) return 'Your Turn! Tap Closed Deck or Open Pile to draw.';

    if (isDiscardPhase) {
      if (hasSelectedCard) {
        if (isWinningDeclaration) {
          return 'Valid Show (0 Pts)! Tap Declare to win!';
        }

        return 'Card selected! Tap Discard or drop in Finish Slot.';
      }

      return 'Drew 14th card! Select 1 card to Discard or Declare.';
    }

    return 'Play your hand!';
  }

  /// The big, real-pixel "whose turn" banner (see TurnBanner).
  Widget _buildMayaTurnBanner(
    BuildContext context,
    WidgetRef ref, {
    required String toastMessage,
    double scale = 1.0,
  }) {
    final tableState = ref.watch(gameTableProvider);
    final notifier = ref.read(gameTableProvider.notifier);
    final TurnBannerState bannerState;
    final String headline;
    String hint;
    VoidCallback? onTap;
    if (notifier.isGameComplete) {
      bannerState = TurnBannerState.idle;
      headline = tableState.isTournamentOver ? 'MATCH OVER' : 'ROUND OVER';
      hint = tableState.isTournamentOver
          ? 'Tap to see the result'
          : 'Tap Next Deal to continue';
      // Always go through the result flow (dialog, then New Tournament),
      // never straight to a reset that hides the final result.
      onTap = () => _checkTournamentStatus(context, ref);
    } else if (tableState.isAwaitingHumanDeclarationShow) {
      bannerState = TurnBannerState.alert;
      headline = 'MAYA DECLARED';
      hint = 'Tap to see her melds, then declare yours';
      onTap = () => _showOpponentDeclarationModal(context, ref);
    } else if (!notifier.isHumanTurn) {
      bannerState = TurnBannerState.opponent;
      headline = "MAYA'S TURN";
      hint = 'Maya is thinking…';
    } else {
      bannerState = TurnBannerState.mine;
      headline = 'YOUR TURN';
      // Short hints so they fit next to the headline on small phones.
      if (notifier.isDrawPhase) {
        hint = 'Draw from Closed Deck or Open Pile';
      } else if (tableState.selectedCard != null &&
          notifier.remainingCardsFormValidDeclaration) {
        hint = 'Valid show! Tap Declare';
      } else if (tableState.selectedCard != null) {
        hint = 'Tap Discard, or Finish to declare';
      } else {
        hint = 'Pick 1 card to discard';
      }
    }
    return TurnBanner(
      headline: headline,
      hint: hint,
      state: bannerState,
      secondsLeft: tableState.turnSecondsRemaining,
      onTap: onTap,
      scale: scale,
    );
  }

  Widget _buildToastPill(String message,
      {VoidCallback? onTap, bool isDesktop = false}) {
    final pill = Container(
      padding: EdgeInsets.symmetric(
        horizontal: isDesktop ? 14 : 10,
        vertical: isDesktop ? 5 : 3.5,
      ),
      decoration: BoxDecoration(
        color: const Color(0xFF0F172A).withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFF334155)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.auto_awesome,
              color: const Color(0xFFFBBF24), size: isDesktop ? 14 : 12),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              message,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: const Color(0xFFFDE68A),
                fontSize: isDesktop ? 12.0 : 10.0,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );

    if (onTap != null) {
      return InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: pill,
      );
    }

    return pill;
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tableTheme = ref.watch(tableThemeProvider);
    ref.listen<GameTableState>(gameTableProvider, (previous, next) {
      if (next.isAwaitingHumanDeclarationShow &&
          (previous == null || !previous.isAwaitingHumanDeclarationShow)) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _showOpponentDeclarationModal(context, ref);
        });
      }
    });

    final tableState = ref.watch(gameTableProvider);

    final notifier = ref.read(gameTableProvider.notifier);
    final uiState = ref.watch(gameUIProvider);

    // Any dialog or menu pushed over the table pauses the turn clock.
    final tableCovered = !(ModalRoute.of(context)?.isCurrent ?? true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      notifier.setTurnTimerPaused(tableCovered);
    });

    final gameState = tableState.gameState;

    final cardGroups = tableState.cardGroups;

    final isHumanTurn = notifier.isHumanTurn;

    final isDrawPhase = notifier.isDrawPhase;

    final isDiscardPhase = notifier.isDiscardPhase;

    final isGameComplete = notifier.isGameComplete;

    final aiPlayer = notifier.aiPlayer;

    final wildJoker = notifier.wildJokerCard;

    final isFirstDrop =
        notifier.isHumanFirstDrop;

    final dropPenalty = isFirstDrop
        ? tableState.gameSettings.firstDropPenalty
        : tableState.gameSettings.middleDropPenalty;

    final canDrop = notifier.canHumanDrop && !isGameComplete;

    final canDiscard = notifier.canDiscard;

    final canDeclare = notifier.canDiscardAndDeclare ||
        tableState.isAwaitingHumanDeclarationShow;

    final size = MediaQuery.of(context).size;

    final isLandscape = size.width > size.height;

    final isDesktop = Responsive.isDesktop(context);

    final isTablet = Responsive.isTablet(context);

    final isMobileLandscape = Responsive.isMobileLandscape(context);

    final isTournamentOver = tableState.isTournamentOver;

    final toastMessage = _computeToastMessage(
      isHumanTurn: isHumanTurn,
      isDrawPhase: isDrawPhase,
      isDiscardPhase: isDiscardPhase,
      isGameComplete: isGameComplete,
      hasSelectedCard: tableState.selectedCard != null,
      isAwaitingDeclarationShow: tableState.isAwaitingHumanDeclarationShow,
      isWinningDeclaration: notifier.remainingCardsFormValidDeclaration,
      isTournamentOver: isTournamentOver,
      currentRound: tableState.roundScores.length,
    );

    final nextDealNumber = tableState.roundScores.length + 1;

    final displayScore = (isHumanTurn &&
            isDiscardPhase &&
            tableState.selectedCard != null &&
            notifier.remainingCardsFormValidDeclaration)
        ? 0
        : tableState.currentScore;

    final isPortrait = !isLandscape;

    // Virtual Design Canvas (1754 x 896 native reference space)

    final mayaAiCanvas = Center(
      child: AspectRatio(
        aspectRatio: 1754 / 896,
        child: FittedBox(
          fit: BoxFit.contain,
          alignment: Alignment.center,
          child: SizedBox(
            width: 1754,
            height: 896,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                // -------------------------------------------------------------

                // -------------------------------------------------------------
                // 1. LAYER 1: 3D PERSPECTIVE WARPED TABLE SURFACE (THE FLAT CARDS)
                // -------------------------------------------------------------
                Positioned.fill(
                  child: RepaintBoundary(
                    child: Transform(
                      alignment: Alignment.center,
                      transform: Matrix4.identity()
                        ..setEntry(3, 2, 0.0016)
                        ..rotateX(-1.15)
                        ..translate(0.0, 200.0),
                      child: SizedBox(
                        width: 1754,
                        height: 896,
                        child: Stack(
                        clipBehavior: Clip.none,
                        children: [
                          Positioned(
                            top: 395,
                            left: 0,
                            right: 0,
                            child: Center(
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.center,
                                children: [
                                  // 1. Closed Deck Stack with Perpendicular Wild Joker Tucked Underneath
                                  _buildPerspectiveClosedDeckWithTuckedJoker(
                                    context: context,
                                    count: gameState.closedDeck.length,
                                    wildJoker: wildJoker,
                                    isClosedJoker:
                                        tableState.gameSettings.isClosedJoker,
                                    isJokerOpened:
                                        tableState.gameSettings.jokerMode ==
                                                'OPEN' ||
                                            tableState.hasHumanOpenedJoker,
                                    hasLife: notifier.hasHumanLife && !tableState.hasDrawnThisTurn && tableState.cardGroups.expand((g) => g.cards).length == 13,
                                    onOpenClosedJoker: () {
                                      if (tableState.hasDrawnThisTurn || tableState.cardGroups.expand((g) => g.cards).length > 13) {
                                        ScaffoldMessenger.of(context).showSnackBar(
                                          const SnackBar(
                                            content: Text('Please discard a card to complete your turn before viewing the Closed Joker.'),
                                            duration: Duration(seconds: 2),
                                          ),
                                        );
                                        return;
                                      }
                                      notifier.openClosedJoker();
                                    },
                                    canDraw: isHumanTurn && isDrawPhase,
                                    onDraw: () => notifier.drawFromClosedDeck(),
                                  ),

                                  const SizedBox(width: 32),

                                  // 2. Open Discard Pile (Showing up to 5 overlapping cards + Drag & Drop Discard Target)
                                  _buildPerspectiveOpenPile(
                                    context: context,
                                    discardPile: gameState.openPile,
                                    wildJoker: notifier.effectiveHumanWildJoker,
                                    canDraw: isHumanTurn && isDrawPhase,
                                    onDraw: () => notifier.drawFromOpenDeck(),
                                    canDiscard: isHumanTurn && isDiscardPhase,
                                    onDiscardCard: (card) =>
                                        notifier.discardCard(card),
                                    onShowHistory: () {
                                      if (gameState.openPile.isNotEmpty) {
                                        DiscardHistoryModal.show(
                                          context,
                                          discardPile: gameState.openPile,
                                          wildJoker:
                                              notifier.effectiveHumanWildJoker,
                                        );
                                      }
                                    },
                                  ),

                                  const SizedBox(width: 32),

                                  // 3. Finish / Declare Slot
                                  _buildPerspectiveFinishSlot(
                                    context: context,
                                    finishCard: (tableState.isRoundOver || tableState.isAwaitingHumanDeclarationShow) ? (tableState.finishCard ?? tableState.botDiscardCard) : null,
                                    wildJoker: notifier.effectiveHumanWildJoker,
                                    isActivated: canDeclare ||
                                        (isHumanTurn &&
                                            isDiscardPhase &&
                                            uiState.isDragging),
                                    canAcceptDrop: (isHumanTurn &&
                                            isDiscardPhase &&
                                            !tableState.isRoundOver) ||
                                        tableState
                                            .isAwaitingHumanDeclarationShow,
                                    canDeclare: canDeclare,
                                    onDeclare: canDeclare
                                        ? () {
                                            if (tableState
                                                .isAwaitingHumanDeclarationShow) {
                                              _handleSubmitDeclarationShow(
                                                  context, ref);
                                            } else {
                                              _handleDiscardAndDeclare(
                                                  context, ref);
                                            }
                                          }
                                        : null,
                                    onCardDeclared: ((isHumanTurn &&
                                                isDiscardPhase &&
                                                !tableState.isRoundOver) ||
                                            tableState
                                                .isAwaitingHumanDeclarationShow)
                                        ? (card) {
                                            if (tableState
                                                .isAwaitingHumanDeclarationShow) {
                                              _handleSubmitDeclarationShow(
                                                  context, ref);
                                            } else {
                                              _handleDiscardAndDeclare(
                                                  context, ref,
                                                  finishCard: card);
                                            }
                                          }
                                        : null,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),

                // Maya AI Host Floating Status Pill
                Positioned(
                  top: 54,
                  left: 0,
                  right: 0,
                  child: Center(
                    child: InkWell(
                      onTap: tableState.isAwaitingHumanDeclarationShow
                          ? () => _showOpponentDeclarationModal(context, ref)
                          : null,
                      borderRadius: BorderRadius.circular(20),
                      child: OpponentPanel(
                        opponent: aiPlayer,
                        isThinking: !isHumanTurn && !isGameComplete,
                        difficultyLabel: tableState.aiDifficultyLabel,
                        isDealer: tableState.isAiDealer,
                        scoreText: null,
                        isHostOverlay: true,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    if (isMobileLandscape) {
      return Scaffold(
        backgroundColor: Colors.transparent,
        body: GameTableBackground(
          theme: tableTheme,
          child: _buildMobileLandscapeLayout(
            context,
            ref,
            tableState: tableState,
            notifier: notifier,
            toastMessage: toastMessage,
            isHumanTurn: isHumanTurn,
            isDrawPhase: isDrawPhase,
            isDiscardPhase: isDiscardPhase,
            isGameComplete: isGameComplete,
            isTournamentOver: isTournamentOver,
            wildJoker: wildJoker,
            canDrop: canDrop,
            dropPenalty: dropPenalty,
            canDiscard: canDiscard,
            canDeclare: canDeclare,
            cardGroups: cardGroups,
            nextDealNumber: nextDealNumber,
          ),
        ),
      );
    }

    return Scaffold(
      backgroundColor: Colors.transparent,
      body: GameTableBackground(
        theme: tableTheme,
        child: Stack(
          children: [
            // 1. Center 3D Table Surface & Maya
            Positioned.fill(
              child: mayaAiCanvas,
            ),

            // 2. Top HUD Navigation & Control Bar (Pinned to literal top: 0 of screen)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: _buildTopHudBar(
                context,
                ref,
                tableState: tableState,
                notifier: notifier,
                toastMessage: toastMessage,
                isGameComplete: isGameComplete,
                isTournamentOver: isTournamentOver,
                wildJoker: wildJoker,
              ),
            ),

            // 3. Player 13-Card Hand Tray (Pinned to literal bottom: 2 of screen, leaving only a few pixels)
            Positioned(
              left: 0,
              right: 0,
              bottom: 2,
              child: Center(
                child: SizedBox(
                  width: isDesktop
                      ? 1440
                      : (Responsive.isTablet(context) ? 1120 : 960),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      RepaintBoundary(
                        child: PlayerHand(
                          cardGroups: cardGroups,
                          wildJokerCard: notifier.effectiveHumanWildJoker,
                          selectedCard: tableState.selectedCard,
                          selectedCards: tableState.selectedCards,
                          isDiscardPhase: isHumanTurn && isDiscardPhase,
                          onCardTap: (card) => notifier.selectCard(card),
                          onCardMoved: (card, fromGroupId, toGroupId) {
                            notifier.moveCardBetweenGroups(
                              card,
                              fromGroupId,
                              toGroupId,
                              cardGroups
                                  .firstWhere((g) => g.id == toGroupId,
                                      orElse: () => cardGroups.first)
                                  .cards
                                  .length,
                            );
                          },
                          onCardMovedToIndex:
                              (card, fromGroupId, toGroupId, insertIndex) {
                            notifier.moveCardBetweenGroups(
                                card, fromGroupId, toGroupId, insertIndex);
                          },
                          onCardReordered: (groupId, oldIndex, newIndex) {
                            notifier.moveCardWithinGroup(
                                groupId, oldIndex, newIndex);
                          },
                          onCardMovedToNewGroup: (card, fromGroupId) {
                            notifier.moveCardToNewGroup(card, fromGroupId);
                          },
                          onCardDragStarted: (card, groupId) {
                            ref
                                .read(gameUIProvider.notifier)
                                .startDrag(card, groupId);
                          },
                          onDragEnded: () {
                            ref.read(gameUIProvider.notifier).endDrag();
                          },
                          onDiscard: (card) {
                            if (isHumanTurn && isDiscardPhase) {
                              notifier.discardCard(card);
                            }
                          },
                        ),
                      ),
                      const SizedBox(height: 2),
                      InkWell(
                        onTap: tableState.isAwaitingHumanDeclarationShow
                            ? () => _showOpponentDeclarationModal(context, ref)
                            : null,
                        borderRadius: BorderRadius.circular(10),
                        child: RoyalLifeChecklistBar(
                          hasFirstLife: notifier.hasHumanLife,
                          hasSecondLife: notifier.hasHumanSecondLife,
                          points: displayScore,
                          isMyTurn: isHumanTurn,
                          turnSeconds: tableState.gameSettings.turnTimerSeconds == 0 ? null : tableState.turnSecondsRemaining,
                          instructionText: toastMessage,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),

            // 4. Left Action Controls: Drop (20), Sort Hand, AI Group
            Positioned(
              left: isDesktop ? 48 : 16,
              bottom: 8,
              child: _buildLeftThumbControls(
                context,
                ref,
                canDrop: canDrop,
                dropPenalty: dropPenalty,
                notifier: notifier,
                isDesktop: isDesktop,
                isTablet: isTablet,
              ),
            ),

            // 5. Right Action Controls: Group, Discard, Declare Hand
            Positioned(
              right: isDesktop ? 48 : 16,
              bottom: 8,
              child: _buildRightThumbControls(
                context,
                ref,
                notifier: notifier,
                tableState: tableState,
                uiState: uiState,
                canDiscard: canDiscard,
                canDeclare: canDeclare,
                isGameComplete: isGameComplete,
                isTournamentOver: isTournamentOver,
                nextDealNumber: nextDealNumber,
                isDesktop: isDesktop,
                isTablet: isTablet,
              ),
            ),

            // 6. Card Animation Layer (Deals & discards flight)
            const Positioned.fill(
              child: CardAnimationLayer(),
            ),

            if (uiState.showSecretJokerReveal &&
                uiState.secretJokerCard != null)
              Positioned.fill(
                child: SecretJokerRevealOverlay(
                  wildJoker: uiState.secretJokerCard!,
                  onDismiss: () => ref
                      .read(gameUIProvider.notifier)
                      .dismissSecretJokerReveal(),
                ),
              ),
          ],
        ),
      ),
    );
  }

  // ===========================================================================
  // MOBILE LANDSCAPE RESPONSIVE LAYOUT (Calibrated from Visual Layout Studio)
  // Canonical Reference Canvas: 1024 x 491 with Proportional FittedBox Scaling
  // ===========================================================================

  Widget _buildMobileLandscapeLayout(
    BuildContext context,
    WidgetRef ref, {
    required GameTableState tableState,
    required GameTableNotifier notifier,
    required String toastMessage,
    required bool isHumanTurn,
    required bool isDrawPhase,
    required bool isDiscardPhase,
    required bool isGameComplete,
    required bool isTournamentOver,
    required Card? wildJoker,
    required bool canDrop,
    required int dropPenalty,
    required bool canDiscard,
    required bool canDeclare,
    required List<CardGroup> cardGroups,
    required int nextDealNumber,
  }) {
    final uiState = ref.watch(gameUIProvider);
    final gameState = tableState.gameState;
    final String modeLabel;
    if (tableState.gameSettings.isPointsRummy) {
      modeLabel = 'POINTS';
    } else if (tableState.gameSettings.isDealsRummy) {
      modeLabel = 'DEALS (${tableState.roundScores.length + 1}/2)';
    } else {
      modeLabel = '${tableState.gameSettings.eliminationScore} POOL';
    }

    final displayScore = (isHumanTurn &&
            isDiscardPhase &&
            tableState.selectedCard != null &&
            notifier.remainingCardsFormValidDeclaration)
        ? 0
        : tableState.currentScore;

    final canvas = _buildMobileLandscapeCanvas(
      context,
      ref,
      tableState: tableState,
      notifier: notifier,
      uiState: uiState,
      gameState: gameState,
      modeLabel: modeLabel,
      displayScore: displayScore,
      toastMessage: toastMessage,
      isHumanTurn: isHumanTurn,
      isDrawPhase: isDrawPhase,
      isDiscardPhase: isDiscardPhase,
      isGameComplete: isGameComplete,
      isTournamentOver: isTournamentOver,
      wildJoker: wildJoker,
      canDrop: canDrop,
      dropPenalty: dropPenalty,
      canDiscard: canDiscard,
      canDeclare: canDeclare,
      cardGroups: cardGroups,
      nextDealNumber: nextDealNumber,
    );

    // The banner lives in real screen pixels over the top gap of the scaled
    // 1024x491 canvas, between the left status box and the Declare/Menu
    // buttons, so its text stays readable however small the phone is.
    // SafeArea keeps a landscape camera cutout off the side buttons.
    return SafeArea(
      top: false,
      bottom: false,
      child: LayoutBuilder(builder: (context, box) {
      final sc = (box.maxWidth / 1024.0) < (box.maxHeight / 491.0)
          ? box.maxWidth / 1024.0
          : box.maxHeight / 491.0;
      final offX = (box.maxWidth - 1024.0 * sc) / 2;
      final offY = (box.maxHeight - 491.0 * sc) / 2;
      return Stack(
        children: [
          Positioned.fill(child: canvas),
          Positioned(
            left: offX + 172 * sc,
            width: 600 * sc,
            // Uses the letterbox band on short phones so it clears Maya's badge.
            top: (offY - 24 + 4 * sc).clamp(2.0, double.infinity),
            child: Center(
              child: _buildMayaTurnBanner(context, ref,
                  toastMessage: toastMessage),
            ),
          ),
        ],
      );
    }),
    );
  }

  Widget _buildMobileLandscapeCanvas(
    BuildContext context,
    WidgetRef ref, {
    required GameTableState tableState,
    required GameTableNotifier notifier,
    required GameUIState uiState,
    required GameState gameState,
    required String modeLabel,
    required int displayScore,
    required String toastMessage,
    required bool isHumanTurn,
    required bool isDrawPhase,
    required bool isDiscardPhase,
    required bool isGameComplete,
    required bool isTournamentOver,
    required Card? wildJoker,
    required bool canDrop,
    required int dropPenalty,
    required bool canDiscard,
    required bool canDeclare,
    required List<CardGroup> cardGroups,
    required int nextDealNumber,
  }) {
    return Center(
      child: AspectRatio(
        aspectRatio: 1024.0 / 491.0,
        child: FittedBox(
          fit: BoxFit.contain,
          alignment: Alignment.center,
          child: SizedBox(
            width: 1024.0,
            height: 491.0,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                // 1. Center Table Cards (Inside Table Circle Felt - Tilted 46 deg)
                Positioned(
                  left: 0,
                  right: 0,
                  top: 243,
                  child: Center(
                    child: Transform(
                      alignment: Alignment.center,
                      transform: Matrix4.identity()
                        ..setEntry(3, 2, 0.0016)
                        ..rotateX(-0.8028),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          // Closed Deck Stack with Perpendicular Tucked Wild Joker
                          _buildMobilePerspectiveClosedDeck(
                            context: context,
                            count: gameState.closedDeck.length,
                            wildJoker: wildJoker,
                            isClosedJoker: tableState.gameSettings.isClosedJoker,
                            isJokerOpened: tableState.gameSettings.jokerMode == 'OPEN' || tableState.hasHumanOpenedJoker,
                            hasLife: notifier.hasHumanLife && !tableState.hasDrawnThisTurn && tableState.cardGroups.expand((g) => g.cards).length == 13,
                            onOpenClosedJoker: () {
                              if (tableState.hasDrawnThisTurn || tableState.cardGroups.expand((g) => g.cards).length > 13) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                    content: Text('Please discard a card to complete your turn before viewing the Closed Joker.'),
                                    duration: Duration(seconds: 2),
                                  ),
                                );
                                return;
                              }
                              notifier.openClosedJoker();
                            },
                            canDraw: isHumanTurn && isDrawPhase,
                            onDraw: () => notifier.drawFromClosedDeck(),
                          ),
                          const SizedBox(width: 22),
                          // Open Discard Pile
                          _buildMobilePerspectiveOpenPile(
                            context: context,
                            discardPile: gameState.openPile,
                            wildJoker: notifier.effectiveHumanWildJoker,
                            canDraw: isHumanTurn && isDrawPhase,
                            onDraw: () => notifier.drawFromOpenDeck(),
                            canDiscard: isHumanTurn && isDiscardPhase,
                            onDiscardCard: (card) => notifier.discardCard(card),
                            onShowHistory: () {
                              if (gameState.openPile.isNotEmpty) {
                                DiscardHistoryModal.show(
                                  context,
                                  discardPile: gameState.openPile,
                                  wildJoker: notifier.effectiveHumanWildJoker,
                                );
                              }
                            },
                          ),
                          const SizedBox(width: 22),
                          // Finish / Declare Slot
                          _buildMobilePerspectiveFinishSlot(
                            context: context,
                            finishCard: (tableState.isRoundOver || tableState.isAwaitingHumanDeclarationShow) ? (tableState.finishCard ?? tableState.botDiscardCard) : null,
                            wildJoker: notifier.effectiveHumanWildJoker,
                            isActivated: canDeclare || (isHumanTurn && isDiscardPhase && uiState.isDragging),
                            canAcceptDrop: (isHumanTurn && isDiscardPhase && !tableState.isRoundOver) ||
                                tableState.isAwaitingHumanDeclarationShow,
                            canDeclare: canDeclare,
                            onDeclare: canDeclare
                                ? () {
                                    if (tableState.isAwaitingHumanDeclarationShow) {
                                      _handleSubmitDeclarationShow(context, ref);
                                    } else {
                                      _handleDiscardAndDeclare(context, ref);
                                    }
                                  }
                                : null,
                            onCardDeclared: ((isHumanTurn && isDiscardPhase && !tableState.isRoundOver) ||
                                    tableState.isAwaitingHumanDeclarationShow)
                                ? (card) {
                                    if (tableState.isAwaitingHumanDeclarationShow) {
                                      _handleSubmitDeclarationShow(context, ref);
                                    } else {
                                      _handleDiscardAndDeclare(context, ref, finishCard: card);
                                    }
                                  }
                                : null,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),

                // 2. Top-Left Brand Pod
                Positioned(
                  left: 7,
                  top: 9,
                  width: 156,
                  height: 42,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      gradient: const LinearGradient(
                        colors: [Color(0xF210192A), Color(0xF7090F1A)],
                      ),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: const Color(0x99D4AF37), width: 1.5),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.6),
                          blurRadius: 10,
                          offset: const Offset(0, 3),
                        ),
                      ],
                    ),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.center,
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            'MAYA AI RUMMY',
                            style: GoogleFonts.outfit(
                              fontSize: 11,
                              fontWeight: FontWeight.w900,
                              color: const Color(0xFFF2CA50),
                              letterSpacing: 0.8,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                            decoration: BoxDecoration(
                              color: const Color(0x33F2CA50),
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(color: const Color(0x88F2CA50), width: 1),
                            ),
                            child: Text(
                              modeLabel,
                              style: GoogleFonts.jetBrainsMono(
                                fontSize: 9,
                                fontWeight: FontWeight.w800,
                                color: const Color(0xFFF2CA50),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),

                // 3. Left Status Pod (Turn countdown timer, 1st Life, 2nd Life, Deadwood)
                Positioned(
                  left: 6,
                  top: 56,
                  width: 156,
                  height: 58,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      gradient: const LinearGradient(
                        colors: [Color(0xF20E1624), Color(0xF7080E18)],
                      ),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: const Color(0x66D4AF37), width: 1),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.5),
                          blurRadius: 8,
                          offset: const Offset(0, 3),
                        ),
                      ],
                    ),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.center,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(
                                isHumanTurn ? 'YOUR TURN' : 'MAYA TURN',
                                style: GoogleFonts.outfit(
                                  fontSize: 9.5,
                                  fontWeight: FontWeight.w800,
                                  color: isHumanTurn ? const Color(0xFF34D399) : const Color(0xFF94A3B8),
                                  letterSpacing: 0.5,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                                decoration: BoxDecoration(
                                  color: const Color(0x26F59E0B),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  tableState.gameSettings.turnTimerSeconds == 0
                                      ? '⏱️ ∞'
                                      : '⏱️ ${tableState.turnSecondsRemaining}s',
                                  style: GoogleFonts.jetBrainsMono(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w800,
                                    color: const Color(0xFFFBBF24),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 3),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Row(
                                children: [
                                  Icon(
                                    notifier.hasHumanLife ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                                    size: 11,
                                    color: notifier.hasHumanLife ? const Color(0xFF10B981) : const Color(0xFF64748B),
                                  ),
                                  const SizedBox(width: 3),
                                  Text(
                                    '1st Life',
                                    style: GoogleFonts.outfit(
                                      fontSize: 9.5,
                                      fontWeight: FontWeight.w700,
                                      color: notifier.hasHumanLife ? const Color(0xFF10B981) : const Color(0xFF64748B),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(width: 8),
                              Row(
                                children: [
                                  Icon(
                                    notifier.hasHumanSecondLife ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                                    size: 11,
                                    color: notifier.hasHumanSecondLife ? const Color(0xFF10B981) : const Color(0xFF64748B),
                                  ),
                                  const SizedBox(width: 3),
                                  Text(
                                    '2nd Life',
                                    style: GoogleFonts.outfit(
                                      fontSize: 9.5,
                                      fontWeight: FontWeight.w700,
                                      color: notifier.hasHumanSecondLife ? const Color(0xFF10B981) : const Color(0xFF64748B),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                          const SizedBox(height: 3),
                          Align(
                            alignment: Alignment.centerRight,
                            child: Text(
                              'PENALTY: $displayScore PTS',
                              style: GoogleFonts.outfit(
                                fontSize: 9.5,
                                fontWeight: FontWeight.w800,
                                color: displayScore == 0 ? const Color(0xFF34D399) : const Color(0xFFFBBF24),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),

                // 4. (Turn banner is drawn outside the canvas, below.)

                // 5. Maya Host Badge
                Positioned(
                  left: 449,
                  top: 48,
                  child: InkWell(
                    onTap: tableState.isAwaitingHumanDeclarationShow
                        ? () => _showOpponentDeclarationModal(context, ref)
                        : null,
                    borderRadius: BorderRadius.circular(16),
                    child: Container(
                      height: 26,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                          colors: [Color(0xE01E1030), Color(0xE010081C)],
                        ),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: const Color(0x80D4AF37), width: 1),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.5),
                            blurRadius: 6,
                          ),
                        ],
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 15,
                            height: 15,
                            decoration: const BoxDecoration(
                              shape: BoxShape.circle,
                              gradient: LinearGradient(colors: [Color(0xFFF2CA50), Color(0xFFD4AF37)]),
                            ),
                            alignment: Alignment.center,
                            child: const Text('D', style: TextStyle(color: Color(0xFF1A1200), fontSize: 9, fontWeight: FontWeight.w900)),
                          ),
                          const SizedBox(width: 6),
                          Text(
                            'Maya (AI Host)',
                            style: GoogleFonts.outfit(
                              color: Colors.white,
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),

                // 6. Top Right: Declare Hand / Next Deal Button (With DragTarget Declare support)
                Positioned(
                  left: 792,
                  top: 10,
                  width: 138,
                  height: 34,
                  child: isGameComplete
                      ? InkWell(
                          onTap: () {
                            if (isTournamentOver) {
                              notifier.resetTournament();
                            } else {
                              _checkTournamentStatus(context, ref);
                            }
                          },
                          borderRadius: BorderRadius.circular(10),
                          child: Container(
                            decoration: BoxDecoration(
                              gradient: const LinearGradient(
                                colors: [Color(0xFFF2CA50), Color(0xFFD4AF37), Color(0xFFAA771C)],
                              ),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: Colors.white, width: 1.5),
                              boxShadow: [
                                BoxShadow(
                                  color: const Color(0xFFF2CA50).withValues(alpha: 0.6),
                                  blurRadius: 10,
                                ),
                              ],
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  isTournamentOver ? Icons.emoji_events_rounded : Icons.play_arrow_rounded,
                                  color: const Color(0xFF241A00),
                                  size: 15,
                                ),
                                const SizedBox(width: 4),
                                Flexible(
                                  child: FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: Text(
                                      isTournamentOver ? 'New Tourney' : 'Deal Next (#$nextDealNumber)',
                                      style: GoogleFonts.outfit(
                                        color: const Color(0xFF241A00),
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w900,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        )
                      : DragTarget<Object>(
                          onWillAcceptWithDetails: (details) =>
                              ((isHumanTurn && isDiscardPhase && !tableState.isRoundOver) ||
                                  tableState.isAwaitingHumanDeclarationShow) &&
                              (details.data is CardDragData || details.data is Card),
                          onAcceptWithDetails: (details) {
                            Card? card;
                            if (details.data is CardDragData) {
                              card = (details.data as CardDragData).card;
                            } else if (details.data is Card) {
                              card = details.data as Card;
                            }
                            if (tableState.isAwaitingHumanDeclarationShow) {
                              _handleSubmitDeclarationShow(context, ref);
                            } else {
                              _handleDiscardAndDeclare(context, ref, finishCard: card);
                            }
                          },
                          builder: (context, candidateData, rejectedData) {
                            final isHovering = candidateData.isNotEmpty;
                            final active = canDeclare || isHovering;

                            return InkWell(
                              onTap: canDeclare
                                  ? () {
                                      if (tableState.isAwaitingHumanDeclarationShow) {
                                        _handleSubmitDeclarationShow(context, ref);
                                      } else {
                                        _handleDiscardAndDeclare(context, ref);
                                      }
                                    }
                                  : null,
                              borderRadius: BorderRadius.circular(10),
                              child: AnimatedOpacity(
                                duration: const Duration(milliseconds: 150),
                                opacity: active ? 1.0 : 0.45,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 6),
                                  decoration: BoxDecoration(
                                    gradient: const LinearGradient(
                                      colors: [Color(0xFF141B26), Color(0xFF0B1018)],
                                    ),
                                    borderRadius: BorderRadius.circular(10),
                                    border: Border.all(
                                      color: isHovering ? const Color(0xFF34D399) : const Color(0xFFF2CA50),
                                      width: isHovering ? 2.2 : 1.8,
                                    ),
                                    boxShadow: [
                                      BoxShadow(
                                        color: isHovering
                                            ? const Color(0xFF34D399).withValues(alpha: 0.6)
                                            : const Color(0xFFF2CA50).withValues(alpha: canDeclare ? 0.35 : 0.0),
                                        blurRadius: 10,
                                      ),
                                    ],
                                  ),
                                  child: Row(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      const Icon(Icons.emoji_events_rounded, color: Color(0xFFF2CA50), size: 14),
                                      const SizedBox(width: 4),
                                      Flexible(
                                        child: FittedBox(
                                          fit: BoxFit.scaleDown,
                                          child: Text(
                                            'Declare Hand',
                                            style: GoogleFonts.outfit(
                                              color: const Color(0xFFF2CA50),
                                              fontSize: 12.5,
                                              fontWeight: FontWeight.w900,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                ),

                // 7. Top Right: 3-Dash MENU Button
                Positioned(
                  left: 939,
                  top: 10,
                  width: 78,
                  height: 34,
                  child: InkWell(
                    onTap: () => _showMobileGameMenu(context, ref),
                    borderRadius: BorderRadius.circular(8),
                    child: Container(
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                          colors: [Color(0xFF2A1E0D), Color(0xFF151A22)],
                        ),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: const Color(0xFFF2CA50), width: 1.5),
                        boxShadow: [
                          BoxShadow(
                            color: const Color(0xFFF2CA50).withValues(alpha: 0.25),
                            blurRadius: 6,
                          ),
                        ],
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Container(width: 14, height: 1.8, color: const Color(0xFFF2CA50)),
                              const SizedBox(height: 2.5),
                              Container(width: 14, height: 1.8, color: const Color(0xFFF2CA50)),
                              const SizedBox(height: 2.5),
                              Container(width: 14, height: 1.8, color: const Color(0xFFF2CA50)),
                            ],
                          ),
                          const SizedBox(width: 5),
                          Text(
                            'MENU',
                            style: GoogleFonts.outfit(
                              color: const Color(0xFFF2CA50),
                              fontSize: 10,
                              fontWeight: FontWeight.w900,
                              letterSpacing: 0.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),

                // 8. Top-Right Discard Button (Directly below Declare & Menu with DragTarget support)
                Positioned(
                  left: 897,
                  top: 52,
                  width: 112,
                  height: 48,
                  child: _buildMobilePillButton(
                    label: 'Discard',
                    icon: Icons.arrow_upward_rounded,
                    gradientColors: [const Color(0xFF1B2230), const Color(0xFF111722)],
                    borderColor: canDiscard ? const Color(0xFF60A5FA) : const Color(0xFF475569),
                    textColor: canDiscard ? Colors.white : const Color(0xFF94A3B8),
                    canAcceptDrop: canDiscard,
                    onCardDropped: (card) => notifier.discardCard(card),
                    onTap: canDiscard
                        ? () {
                            if (tableState.selectedCard != null) {
                              notifier.discardCard(tableState.selectedCard!);
                            }
                          }
                        : null,
                  ),
                ),

                // 9. Left Action Buttons Stack (All 112px x 38px)
                // Group Button
                Positioned(
                  left: 6,
                  top: 122,
                  width: 112,
                  height: 52,
                  child: _buildMobilePillButton(
                    label: 'Group',
                    icon: Icons.folder_rounded,
                    gradientColors: [const Color(0xFF2F62C9), const Color(0xFF1E4498)],
                    borderColor: const Color(0xFF60A5FA),
                    textColor: Colors.white,
                    onTap: () => notifier.groupSelectedCards(),
                  ),
                ),
                // Drop (40)
                Positioned(
                  left: 6,
                  top: 182,
                  width: 112,
                  height: 52,
                  child: _buildMobilePillButton(
                    label: 'Drop ($dropPenalty)',
                    icon: Icons.flag_rounded,
                    gradientColors: canDrop
                        ? [const Color(0xFFA82020), const Color(0xFF7E1515)]
                        : [const Color(0xFF221616), const Color(0xFF181010)],
                    borderColor: canDrop ? const Color(0xFFEF4444) : const Color(0x66EF4444),
                    textColor: canDrop ? Colors.white : const Color(0xFF94A3B8),
                    onTap: canDrop ? () => _handleDrop(context, ref) : null,
                  ),
                ),
                // Sort Hand
                Positioned(
                  left: 6,
                  top: 242,
                  width: 112,
                  height: 52,
                  child: _buildMobilePillButton(
                    label: 'Sort Hand',
                    icon: Icons.swap_vert_rounded,
                    gradientColors: [const Color(0xFF2D7D46), const Color(0xFF1E5C32)],
                    borderColor: const Color(0xFF10B981),
                    textColor: Colors.white,
                    onTap: () => notifier.sortHandAscending(),
                  ),
                ),
                // AI Group
                Positioned(
                  left: 6,
                  top: 302,
                  width: 112,
                  height: 52,
                  child: _buildMobilePillButton(
                    label: 'AI Group',
                    icon: Icons.auto_awesome_rounded,
                    gradientColors: [const Color(0xFF6A3EA1), const Color(0xFF502A82)],
                    borderColor: const Color(0xFFA855F7),
                    textColor: Colors.white,
                    onTap: () => notifier.autoGroupHand(),
                  ),
                ),

                // 10. Grouped Player Hand (Full 938px width rack, 14 cards fit without scrolling)
                Positioned(
                  left: 44,
                  top: 335,
                  width: 938,
                  child: PlayerHand(
                    cardGroups: cardGroups,
                    wildJokerCard: notifier.effectiveHumanWildJoker,
                    selectedCard: tableState.selectedCard,
                    selectedCards: tableState.selectedCards,
                    isDiscardPhase: isHumanTurn && isDiscardPhase,
                    customCardWidth: 90.0,
                    customCardHeight: 130.0,
                    customCardOverlap: 44.0,
                    customGroupSpacing: 16.0,
                    onCardTap: (card) => notifier.selectCard(card),
                    onCardMoved: (card, fromGroupId, toGroupId) {
                      notifier.moveCardBetweenGroups(
                        card,
                        fromGroupId,
                        toGroupId,
                        cardGroups.firstWhere((g) => g.id == toGroupId, orElse: () => cardGroups.first).cards.length,
                      );
                    },
                    onCardMovedToIndex: (card, fromGroupId, toGroupId, insertIndex) {
                      notifier.moveCardBetweenGroups(card, fromGroupId, toGroupId, insertIndex);
                    },
                    onCardReordered: (groupId, oldIndex, newIndex) {
                      notifier.moveCardWithinGroup(groupId, oldIndex, newIndex);
                    },
                    onCardMovedToNewGroup: (card, fromGroupId) {
                      notifier.moveCardToNewGroup(card, fromGroupId);
                    },
                    onCardDragStarted: (card, groupId) {
                      ref.read(gameUIProvider.notifier).startDrag(card, groupId);
                    },
                    onDragEnded: () {
                      ref.read(gameUIProvider.notifier).endDrag();
                    },
                    onDiscard: (card) {
                      if (isHumanTurn && isDiscardPhase) {
                        notifier.discardCard(card);
                      }
                    },
                  ),
                ),

                // 10. Card Animation Layer (Deal & Discard flights)
                const Positioned.fill(
                  child: CardAnimationLayer(),
                ),

                if (uiState.showSecretJokerReveal && uiState.secretJokerCard != null)
                  Positioned.fill(
                    child: SecretJokerRevealOverlay(
                      wildJoker: uiState.secretJokerCard!,
                      onDismiss: () => ref.read(gameUIProvider.notifier).dismissSecretJokerReveal(),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMobilePerspectiveClosedDeck({
    required BuildContext context,
    required int count,
    required Card? wildJoker,
    required bool isClosedJoker,
    required bool isJokerOpened,
    required bool hasLife,
    required VoidCallback onOpenClosedJoker,
    required bool canDraw,
    required VoidCallback onDraw,
  }) {
    const double cardW = 58.0;
    const double cardH = 82.0;
    final bool showJokerFace = !isClosedJoker || isJokerOpened;

    return SizedBox(
      width: cardW + 36.0,
      height: cardH,
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.centerRight,
        children: [
          // Perpendicular Wild Joker tucked horizontally underneath peeking to the left
          Positioned(
            left: 2,
            top: (cardH - cardW) / 2,
            child: Transform.rotate(
              angle: -math.pi / 2,
              child: Container(
                width: cardW,
                height: cardH,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(6),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.65),
                      blurRadius: 6,
                      offset: const Offset(2, 3),
                    ),
                  ],
                ),
                child: (showJokerFace && wildJoker != null)
                    ? CardWidget(
                        card: wildJoker,
                        isWildJoker: true,
                        width: cardW,
                        height: cardH,
                      )
                    : GestureDetector(
                        onTap: () {
                          if (!showJokerFace) {
                            if (hasLife) {
                              onOpenClosedJoker();
                            } else {
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text('Form a Pure Sequence (Life) of 3+ cards to view the Joker.'),
                                  duration: Duration(seconds: 2),
                                ),
                              );
                            }
                          }
                        },
                        child: Stack(
                          alignment: Alignment.center,
                          children: [
                            CardBackWidget(
                              width: cardW,
                              height: cardH,
                              showPulse: hasLife,
                            ),
                            Container(
                              padding: const EdgeInsets.all(4.5),
                              decoration: BoxDecoration(
                                color: hasLife ? const Color(0xFFF59E0B) : Colors.black87,
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: hasLife ? Colors.white : Colors.amber.shade700,
                                  width: 1.0,
                                ),
                              ),
                              child: Icon(
                                hasLife ? Icons.lock_open_rounded : Icons.lock_outline_rounded,
                                size: 14,
                                color: hasLife ? Colors.black : Colors.amber.shade200,
                              ),
                            ),
                          ],
                        ),
                      ),
              ),
            ),
          ),
          // Face-down closed deck stack on top
          Positioned(
            right: 0,
            top: 0,
            child: GestureDetector(
              onTap: canDraw ? onDraw : null,
              child: Container(
                width: cardW,
                height: cardH,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(6),
                  boxShadow: [
                    BoxShadow(
                      color: canDraw
                          ? const Color(0xFFF2CA50).withValues(alpha: 0.6)
                          : Colors.black.withValues(alpha: 0.7),
                      blurRadius: canDraw ? 10 : 6,
                    ),
                  ],
                ),
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    CardBackWidget(
                      width: cardW,
                      height: cardH,
                      onTap: canDraw ? onDraw : null,
                    ),
                    Positioned(
                      bottom: -4,
                      right: 2,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                        decoration: BoxDecoration(
                          color: const Color(0xF20E141E),
                          border: Border.all(color: const Color(0xFFF2CA50), width: 1),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          'CLOSED ($count)',
                          style: GoogleFonts.jetBrainsMono(
                            fontSize: 7.5,
                            fontWeight: FontWeight.w800,
                            color: const Color(0xFFF2CA50),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMobilePerspectiveOpenPile({
    required BuildContext context,
    required List<Card> discardPile,
    required Card? wildJoker,
    required bool canDraw,
    required VoidCallback onDraw,
    required bool canDiscard,
    required void Function(Card)? onDiscardCard,
    required VoidCallback onShowHistory,
  }) {
    const double cardW = 58.0;
    const double cardH = 82.0;
    final visibleDiscards = discardPile.length <= 5
        ? discardPile
        : discardPile.sublist(discardPile.length - 5);
    final count = visibleDiscards.length;
    final double stepX = 18.0;
    final double totalWidth = count <= 1 ? cardW : (cardW + (count - 1) * stepX);

    final pileWidget = SizedBox(
      width: totalWidth,
      height: cardH,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          if (count == 0)
            Positioned(
              left: 0,
              top: 0,
              child: Container(
                width: cardW,
                height: cardH,
                decoration: BoxDecoration(
                  color: Colors.black45,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: Colors.white24, width: 1),
                ),
                child: const Center(
                  child: Text('EMPTY', style: TextStyle(color: Colors.white38, fontSize: 9)),
                ),
              ),
            ),

          // Render up to 5 cards with horizontal fan overlap (replicated from desktop)
          for (var i = 0; i < count; i++) ...[
            Positioned(
              left: i * stepX,
              top: 0,
              child: GestureDetector(
                onTap: (i == count - 1 && canDraw) ? onDraw : onShowHistory,
                child: Container(
                  width: cardW,
                  height: cardH,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(6),
                    boxShadow: [
                      BoxShadow(
                        color: (i == count - 1 && canDraw)
                            ? const Color(0xFF10B981).withValues(alpha: 0.7)
                            : Colors.black.withValues(alpha: 0.55),
                        blurRadius: (i == count - 1 && canDraw) ? 10 : 4,
                        offset: const Offset(1, 1),
                      ),
                    ],
                  ),
                  child: CardWidget(
                    card: visibleDiscards[i],
                    width: cardW,
                    height: cardH,
                    isWildJoker: wildJoker != null && visibleDiscards[i].rank == wildJoker.rank,
                  ),
                ),
              ),
            ),
          ],

          // History icon on top right of the fan if there are cards
          if (count > 0)
            Positioned(
              top: -8,
              right: -8,
              child: GestureDetector(
                onTap: onShowHistory,
                child: Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: const Color(0xFF0F172A),
                    shape: BoxShape.circle,
                    border: Border.all(color: const Color(0xFFFBBF24), width: 1.0),
                    boxShadow: const [
                      BoxShadow(color: Colors.black, blurRadius: 4),
                    ],
                  ),
                  child: const Icon(
                    Icons.history_rounded,
                    size: 11,
                    color: Color(0xFFFBBF24),
                  ),
                ),
              ),
            ),

          Positioned(
            bottom: -15,
            left: 0,
            right: 0,
            child: Center(
              child: Text(
                count > 1 ? 'OPEN PILE ($count)' : 'OPEN PILE',
                style: GoogleFonts.outfit(
                  fontSize: 8.5,
                  fontWeight: FontWeight.w800,
                  color: Colors.white,
                  shadows: const [Shadow(color: Colors.black, blurRadius: 4)],
                ),
              ),
            ),
          ),
        ],
      ),
    );

    return DragTarget<Object>(
      onWillAcceptWithDetails: (details) =>
          canDiscard && (details.data is CardDragData || details.data is Card),
      onAcceptWithDetails: (details) {
        Card? card;
        if (details.data is CardDragData) {
          card = (details.data as CardDragData).card;
        } else if (details.data is Card) {
          card = details.data as Card;
        }
        if (card != null && onDiscardCard != null) {
          onDiscardCard(card);
        }
      },
      builder: (context, candidateData, rejectedData) {
        final bool isTargetHovered = candidateData.isNotEmpty;
        return AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            boxShadow: isTargetHovered
                ? [
                    BoxShadow(
                      color: const Color(0xFF10B981).withValues(alpha: 0.8),
                      blurRadius: 14,
                      spreadRadius: 2,
                    ),
                  ]
                : null,
          ),
          child: pileWidget,
        );
      },
    );
  }

  Widget _buildMobilePerspectiveFinishSlot({
    required BuildContext context,
    required bool isActivated,
    required bool canAcceptDrop,
    required bool canDeclare,
    Card? finishCard,
    Card? wildJoker,
    VoidCallback? onDeclare,
    void Function(Card)? onCardDeclared,
  }) {
    const double cardW = 58.0;
    const double cardH = 82.0;

    if (finishCard != null) {
      return Container(
        width: cardW,
        height: cardH,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(6),
          boxShadow: [
            BoxShadow(
              color: const Color(0xFFFBBF24).withValues(alpha: 0.7),
              blurRadius: 12,
              spreadRadius: 1.5,
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(6),
          child: Stack(
            children: [
              CardWidget(
                card: finishCard,
                isWildJoker: wildJoker != null && JokerUtils.isWildJoker(finishCard, wildJoker),
                width: cardW,
                height: cardH,
              ),
              Positioned(
                bottom: 0,
                left: 0,
                right: 0,
                child: Container(
                  color: Colors.black.withOpacity(0.75),
                  padding: const EdgeInsets.symmetric(vertical: 1.5),
                  child: Text(
                    'FINISH',
                    textAlign: TextAlign.center,
                    style: GoogleFonts.outfit(
                      fontSize: 8.5,
                      fontWeight: FontWeight.bold,
                      color: const Color(0xFFFBBF24),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    return DragTarget<Object>(
      onWillAcceptWithDetails: (details) =>
          canAcceptDrop && (details.data is CardDragData || details.data is Card),
      onAcceptWithDetails: (details) {
        Card? card;
        if (details.data is CardDragData) {
          card = (details.data as CardDragData).card;
        } else if (details.data is Card) {
          card = details.data as Card;
        }
        if (card != null && onCardDeclared != null) {
          onCardDeclared(card);
        }
      },
      builder: (context, candidateData, rejectedData) {
        final isHovering = candidateData.isNotEmpty;
        final active = isActivated || isHovering || canDeclare;

        return GestureDetector(
          onTap: canDeclare ? onDeclare : null,
          child: Container(
            width: cardW,
            height: cardH,
            decoration: BoxDecoration(
              gradient: RadialGradient(
                colors: active
                    ? [const Color(0x33F59E0B), const Color(0x22FBBF24)]
                    : [const Color(0x33120424), const Color(0x220A0214)],
              ),
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: active ? const Color(0xFFFBBF24) : const Color(0x55F59E0B),
                width: active ? 2.0 : 1.2,
              ),
              boxShadow: active
                  ? [
                      BoxShadow(
                        color: const Color(0xFFFBBF24).withValues(alpha: 0.5),
                        blurRadius: 12,
                      ),
                    ]
                  : null,
            ),
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.star_rounded, color: const Color(0xFFF2CA50), size: active ? 18 : 14),
                      Text(
                        'FINISH',
                        style: GoogleFonts.outfit(
                          fontSize: 9,
                          fontWeight: FontWeight.w900,
                          color: const Color(0xFFF2CA50),
                          letterSpacing: 0.5,
                        ),
                      ),
                      Text(
                        '14th Card',
                        style: GoogleFonts.outfit(
                          fontSize: 7.5,
                          fontWeight: FontWeight.w700,
                          color: const Color(0xAAF2CA50),
                        ),
                      ),
                    ],
                  ),
                ),
                Positioned(
                  bottom: -14,
                  left: 0,
                  right: 0,
                  child: Center(
                    child: Text(
                      'DECLARE',
                      style: GoogleFonts.outfit(
                        fontSize: 8.5,
                        fontWeight: FontWeight.w800,
                        color: active ? const Color(0xFFF2CA50) : Colors.white60,
                        shadows: const [Shadow(color: Colors.black, blurRadius: 4)],
                      ),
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

  Widget _buildMobilePillButton({
    required String label,
    required IconData icon,
    required List<Color> gradientColors,
    required Color borderColor,
    required Color textColor,
    required VoidCallback? onTap,
    void Function(Card)? onCardDropped,
    bool canAcceptDrop = false,
  }) {
    final enabled = onTap != null || canAcceptDrop;

    Widget buttonBody(bool isHovering) {
      return Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(colors: gradientColors),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: isHovering ? const Color(0xFFF2CA50) : borderColor,
            width: isHovering ? 2.0 : 1.4,
          ),
          boxShadow: [
            BoxShadow(
              color: isHovering
                  ? const Color(0xFFF2CA50).withValues(alpha: 0.6)
                  : Colors.black.withValues(alpha: 0.5),
              blurRadius: isHovering ? 10 : 6,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, color: isHovering ? const Color(0xFFF2CA50) : textColor, size: 17),
              const SizedBox(width: 5),
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    label,
                    style: GoogleFonts.outfit(
                      color: isHovering ? const Color(0xFFF2CA50) : textColor,
                      fontSize: 15,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.2,
                    ),
                    maxLines: 1,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (canAcceptDrop && onCardDropped != null) {
      return DragTarget<Object>(
        onWillAcceptWithDetails: (details) =>
            canAcceptDrop && (details.data is CardDragData || details.data is Card),
        onAcceptWithDetails: (details) {
          Card? card;
          if (details.data is CardDragData) {
            card = (details.data as CardDragData).card;
          } else if (details.data is Card) {
            card = details.data as Card;
          }
          if (card != null) {
            onCardDropped(card);
          }
        },
        builder: (context, candidateData, rejectedData) {
          final isHovering = candidateData.isNotEmpty;
          return InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(12),
            child: AnimatedOpacity(
              duration: const Duration(milliseconds: 150),
              opacity: (enabled || isHovering) ? 1.0 : 0.45,
              child: buttonBody(isHovering),
            ),
          );
        },
      );
    }

    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: AnimatedOpacity(
        duration: const Duration(milliseconds: 150),
        opacity: enabled ? 1.0 : 0.45,
        child: buttonBody(false),
      ),
    );
  }

  void _showMobileGameMenu(BuildContext context, WidgetRef ref) {
    showDialog(
      context: context,
      barrierColor: Colors.black38,
      barrierDismissible: true,
      builder: (ctx) {
        return Stack(
          children: [
            Positioned(
              top: 48,
              right: 12,
              child: Material(
                color: Colors.transparent,
                child: Container(
                  constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height - 60),
                  width: 205,
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [Color(0xF510192A), Color(0xF9090F1A)],
                    ),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: const Color(0xFFF2CA50), width: 1.5),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.85),
                        blurRadius: 18,
                        offset: const Offset(0, 4),
                      ),
                      BoxShadow(
                        color: const Color(0xFFF2CA50).withValues(alpha: 0.25),
                        blurRadius: 10,
                      ),
                    ],
                  ),
                  child: SingleChildScrollView(
                    child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Row(
                            children: [
                              const Icon(Icons.menu_rounded, color: Color(0xFFF2CA50), size: 15),
                              const SizedBox(width: 6),
                              Text(
                                'GAME MENU',
                                style: GoogleFonts.cinzel(
                                  color: const Color(0xFFF2CA50),
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w900,
                                  letterSpacing: 0.8,
                                ),
                              ),
                            ],
                          ),
                          InkWell(
                            onTap: () => Navigator.of(ctx).pop(),
                            borderRadius: BorderRadius.circular(12),
                            child: const Padding(
                              padding: EdgeInsets.all(2),
                              child: Icon(Icons.close_rounded, color: Colors.white60, size: 16),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      const Divider(color: Color(0x33D4AF37), height: 1),
                      const SizedBox(height: 6),
                      _buildMenuButton(
                        icon: Icons.leaderboard_rounded,
                        iconColor: const Color(0xFF60A5FA),
                        title: 'Live Scorecard',
                        onTap: () {
                          Navigator.of(ctx).pop();
                          _openScoreCard(context, ref);
                        },
                      ),
                      _buildMenuButton(
                        icon: Icons.settings_rounded,
                        iconColor: const Color(0xFFFBBF24),
                        title: 'Table Settings',
                        onTap: () {
                          Navigator.of(ctx).pop();
                          _openSettings(context, ref);
                        },
                      ),
                      _buildMenuButton(
                        icon: Icons.palette_outlined,
                        iconColor: AppColors.accent,
                        title: 'Table theme',
                        onTap: () {
                          Navigator.of(ctx).pop();
                          showTableThemePicker(context);
                        },
                      ),
                      _buildMenuButton(
                        icon: Icons.history_rounded,
                        iconColor: const Color(0xFFA78BFA),
                        title: 'Action Logs',
                        onTap: () {
                          Navigator.of(ctx).pop();
                          _openGameLogs(context, ref);
                        },
                      ),
                      _buildMenuButton(
                        icon: Icons.exit_to_app_rounded,
                        iconColor: const Color(0xFFF87171),
                        title: 'Exit Game',
                        isDestructive: true,
                        onTap: () {
                          Navigator.of(ctx).pop();
                          _handleExitGame(context, ref);
                        },
                      ),
                    ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildMenuButton({
    required IconData icon,
    required Color iconColor,
    required String title,
    required VoidCallback onTap,
    bool isDestructive = false,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Container(
        constraints: const BoxConstraints(minHeight: 36),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        margin: const EdgeInsets.symmetric(vertical: 2.5),
        decoration: BoxDecoration(
          color: isDestructive ? const Color(0x22EF4444) : const Color(0x18FFFFFF),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: isDestructive ? const Color(0x55EF4444) : const Color(0x28D4AF37),
            width: 1.0,
          ),
        ),
        child: Row(
          children: [
            Icon(icon, color: iconColor, size: 16),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                title,
                style: GoogleFonts.outfit(
                  color: isDestructive ? const Color(0xFFFCA5A5) : Colors.white,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            Icon(
              Icons.chevron_right_rounded,
              color: isDestructive ? const Color(0x66FCA5A5) : Colors.white30,
              size: 15,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMenuItem({
    required IconData icon,
    required Color iconColor,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    bool highlight = false,
    bool isDestructive = false,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 4),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: highlight ? const Color(0x1F10B981) : const Color(0x14FFFFFF),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: highlight
                ? const Color(0xFF10B981)
                : (isDestructive ? const Color(0x66EF4444) : const Color(0x22D4AF37)),
            width: highlight ? 1.4 : 1.0,
          ),
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(7),
              decoration: BoxDecoration(
                color: iconColor.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Icon(icon, color: iconColor, size: 18),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: GoogleFonts.outfit(
                      color: isDestructive ? const Color(0xFFFCA5A5) : Colors.white,
                      fontSize: 13,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  Text(
                    subtitle,
                    style: GoogleFonts.outfit(
                      color: Colors.white60,
                      fontSize: 10.5,
                    ),
                  ),
                ],
              ),
            ),
            const Icon(Icons.chevron_right_rounded, color: Colors.white38, size: 18),
          ],
        ),
      ),
    );
  }

  // --- 3D Perspective Card Elements for Flat Table Surface ---

  static const double _tableCardW = 84.0;

  static const double _tableCardH = 117.6;

  /// Closed Deck Stack with Perpendicular Wild Joker tucked horizontally underneath

  /// Closed Deck Stack with Perpendicular Wild Joker tucked horizontally underneath
  Widget _buildPerspectiveClosedDeckWithTuckedJoker({
    required BuildContext context,
    required int count,
    required Card? wildJoker,
    required bool isClosedJoker,
    required bool isJokerOpened,
    required bool hasLife,
    required VoidCallback onOpenClosedJoker,
    required bool canDraw,
    required VoidCallback onDraw,
  }) {
    final bool showJokerFace = !isClosedJoker || isJokerOpened;
    const double jokerW = 65.0;
    const double jokerH = 91.0;

    return SizedBox(
      width: _tableCardW + 42.0,
      height: _tableCardH,
      child: Stack(
        clipBehavior: Clip.none,
        alignment: Alignment.centerRight,
        children: [
          // 1. Perpendicular Wild Joker tucked under the closed deck peeking to the left
          Positioned(
            left: 8,
            top: (_tableCardH - jokerW) / 2,
            child: Transform.rotate(
              angle: -math.pi / 2,
              child: Container(
                width: jokerW,
                height: jokerH,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.65),
                      blurRadius: 8,
                      offset: const Offset(2, 3),
                    ),
                  ],
                ),
                child: (showJokerFace && wildJoker != null)
                    ? CardWidget(
                        card: wildJoker,
                        isWildJoker: false,
                        width: jokerW,
                        height: jokerH,
                      )
                    : GestureDetector(
                        onTap: () {
                          if (!showJokerFace) {
                            if (hasLife) {
                              onOpenClosedJoker();
                            } else {
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text('Form a Pure Sequence (Life) of 3+ cards to view the Joker.'),
                                  duration: Duration(seconds: 2),
                                ),
                              );
                            }
                          }
                        },
                        child: Stack(
                          alignment: Alignment.center,
                          children: [
                            CardBackWidget(
                              width: jokerW,
                              height: jokerH,
                              showPulse: hasLife,
                            ),
                            Container(
                              padding: const EdgeInsets.all(6),
                              decoration: BoxDecoration(
                                color: hasLife ? const Color(0xFFF59E0B) : Colors.black87,
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: hasLife ? Colors.white : Colors.amber.shade700,
                                  width: 1.2,
                                ),
                              ),
                              child: Icon(
                                hasLife ? Icons.lock_open_rounded : Icons.lock_outline_rounded,
                                size: 16,
                                color: hasLife ? Colors.black : Colors.amber.shade200,
                              ),
                            ),
                          ],
                        ),
                      ),
              ),
            ),
          ),

          // 2. Physical 3D paper stack effect: layered card rims under top card
          Positioned(
            right: 4.5,
            top: 4.5,
            child: Container(
              width: _tableCardW,
              height: _tableCardH,
              decoration: BoxDecoration(
                color: const Color(0xFFEFE6D5),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: const Color(0x445D4037), width: 0.8),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.45),
                    blurRadius: 4,
                    offset: const Offset(1, 2),
                  ),
                ],
              ),
            ),
          ),
          Positioned(
            right: 2.5,
            top: 2.5,
            child: Container(
              width: _tableCardW,
              height: _tableCardH,
              decoration: BoxDecoration(
                color: const Color(0xFFF6F0E4),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: const Color(0x335D4037), width: 0.8),
              ),
            ),
          ),

          // 3. Top Interactive Closed Deck Card
          Positioned(
            right: 0,
            top: 0,
            child: GestureDetector(
              onTap: canDraw ? onDraw : null,
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  boxShadow: [
                    BoxShadow(
                      color: canDraw
                          ? const Color(0xFFF59E0B).withValues(alpha: 0.55)
                          : Colors.black.withValues(alpha: 0.65),
                      blurRadius: canDraw ? 14 : 7,
                      spreadRadius: canDraw ? 2.5 : 0,
                      offset: const Offset(1, 3),
                    ),
                  ],
                ),
                child: CardBackWidget(
                  width: _tableCardW,
                  height: _tableCardH,
                  showPulse: canDraw,
                ),
              ),
            ),
          ),

          // 4. Deck Count Chip Badge
          Positioned(
            top: 6,
            right: 6,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFF2C1E12), Color(0xFF140D07)],
                ),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFFF2CA50), width: 1.0),
                boxShadow: const [
                  BoxShadow(
                    color: Colors.black,
                    blurRadius: 4,
                    offset: Offset(0, 2),
                  ),
                ],
              ),
              child: Text(
                '$count',
                style: GoogleFonts.outfit(
                  color: const Color(0xFFFDE68A),
                  fontSize: 11,
                  fontWeight: FontWeight.w900,
                  letterSpacing: 0.4,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Open Discard Pile showing up to 5 overlapping discarded cards + Drag & Drop Discard Target
  Widget _buildPerspectiveOpenPile({
    required BuildContext context,
    required List<Card> discardPile,
    required Card? wildJoker,
    required bool canDraw,
    required VoidCallback onDraw,
    required bool canDiscard,
    required void Function(Card)? onDiscardCard,
    required VoidCallback onShowHistory,
  }) {
    final visibleDiscards = discardPile.length <= 5
        ? discardPile
        : discardPile.sublist(discardPile.length - 5);
    final count = visibleDiscards.length;
    final double stepX =
        _tableCardW * 0.46; // ~50% overlap showing half of each previous card
    final totalWidth =
        count <= 1 ? _tableCardW : (_tableCardW + (count - 1) * stepX);

    final pileWidget = SizedBox(
      width: totalWidth,
      height: _tableCardH,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          if (count == 0)
            Positioned(
              left: 0,
              top: 0,
              child: Container(
                width: _tableCardW,
                height: _tableCardH,
                decoration: BoxDecoration(
                  color: Colors.black45,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.white24, width: 1),
                ),
                child: const Center(
                  child: Text(
                    'EMPTY',
                    style: TextStyle(color: Colors.white38, fontSize: 11),
                  ),
                ),
              ),
            ),

          // Render last up to 5 cards overlapping horizontally
          for (var i = 0; i < count; i++) ...[
            Positioned(
              left: i * stepX,
              top: 0,
              child: GestureDetector(
                onTap: (i == count - 1 && canDraw) ? onDraw : null,
                child: Container(
                  width: _tableCardW,
                  height: _tableCardH,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(8),
                    boxShadow: [
                      BoxShadow(
                        color: (i == count - 1 && canDraw)
                            ? const Color(0xFFF59E0B).withValues(alpha: 0.55)
                            : Colors.black.withValues(alpha: 0.5),
                        blurRadius: (i == count - 1 && canDraw) ? 12 : 5,
                        offset: const Offset(1, 2),
                      ),
                    ],
                  ),
                  child: CardWidget(
                    card: visibleDiscards[i],
                    isWildJoker:
                        JokerUtils.isWildJoker(visibleDiscards[i], wildJoker),
                    width: _tableCardW,
                    height: _tableCardH,
                  ),
                ),
              ),
            ),
          ],

          // History Modal Button on top right of the discard fan
          if (count > 0)
            Positioned(
              top: -6,
              right: -6,
              child: GestureDetector(
                onTap: onShowHistory,
                child: Container(
                  padding: const EdgeInsets.all(4.5),
                  decoration: BoxDecoration(
                    color: const Color(0xFF0F172A),
                    shape: BoxShape.circle,
                    border:
                        Border.all(color: const Color(0xFFFBBF24), width: 1.0),
                    boxShadow: const [
                      BoxShadow(
                        color: Colors.black,
                        blurRadius: 4,
                      ),
                    ],
                  ),
                  child: const Icon(
                    Icons.history_rounded,
                    size: 14,
                    color: Color(0xFFFDE68A),
                  ),
                ),
              ),
            ),
        ],
      ),
    );

    // Wrap in DragTarget for Drag & Drop Discarding!
    return DragTarget<Object>(
      onWillAcceptWithDetails: (_) => canDiscard,
      onAcceptWithDetails: (details) {
        if (details.data is CardDragData) {
          onDiscardCard?.call((details.data as CardDragData).card);
        } else if (details.data is Card) {
          onDiscardCard?.call(details.data as Card);
        }
      },
      builder: (context, candidateData, rejectedData) {
        final isHovering = candidateData.isNotEmpty;
        return AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            boxShadow: isHovering
                ? [
                    BoxShadow(
                      color: const Color(0xFFF2CA50).withValues(alpha: 0.75),
                      blurRadius: 18,
                      spreadRadius: 3,
                    ),
                  ]
                : null,
          ),
          child: pileWidget,
        );
      },
    );
  }

  /// Finish / Declare Slot with Drag & Drop declaration support
  Widget _buildPerspectiveFinishSlot({
    required BuildContext context,
    required bool isActivated,
    required bool canAcceptDrop,
    required bool canDeclare,
    Card? finishCard,
    Card? wildJoker,
    VoidCallback? onDeclare,
    void Function(Card)? onCardDeclared,
  }) {
    if (finishCard != null) {
      return Container(
        width: _tableCardW,
        height: _tableCardH,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(8),
          boxShadow: [
            BoxShadow(
              color: const Color(0xFFFBBF24).withValues(alpha: 0.75),
              blurRadius: 16,
              spreadRadius: 2,
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: Stack(
            children: [
              CardWidget(
                card: finishCard,
                isWildJoker: wildJoker != null && JokerUtils.isWildJoker(finishCard, wildJoker),
                width: _tableCardW,
                height: _tableCardH,
              ),
              Positioned(
                bottom: 0,
                left: 0,
                right: 0,
                child: Container(
                  color: Colors.black.withOpacity(0.75),
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Text(
                    'FINISH',
                    textAlign: TextAlign.center,
                    style: GoogleFonts.outfit(
                      fontSize: 10,
                      fontWeight: FontWeight.bold,
                      color: const Color(0xFFFBBF24),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    Widget buildSlotContainer(bool isHovering) {
      final active = isActivated || isHovering || canDeclare;
      return GestureDetector(
        onTap: canDeclare ? onDeclare : null,
        child: Container(
          width: _tableCardW,
          height: _tableCardH,
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: active
                  ? [
                      const Color(0x44F59E0B),
                      const Color(0x22FBBF24),
                    ]
                  : [
                      const Color(0x33120424),
                      const Color(0x220A0214),
                    ],
            ),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: active ? const Color(0xFFFBBF24) : const Color(0x55F59E0B),
              width: active ? 2.2 : 1.5,
            ),
            boxShadow: active
                ? [
                    BoxShadow(
                      color: const Color(0xFFFBBF24)
                          .withValues(alpha: isHovering ? 0.8 : 0.55),
                      blurRadius: isHovering ? 20 : 14,
                      spreadRadius: isHovering ? 3.5 : 2.5,
                    ),
                  ]
                : null,
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                Icons.emoji_events_rounded,
                color: active
                    ? const Color(0xFFFBBF24)
                    : const Color(0xFFFBBF24).withValues(alpha: 0.6),
                size: 26,
              ),
              const SizedBox(height: 6),
              Text(
                'FINISH',
                style: GoogleFonts.outfit(
                  fontSize: 13,
                  fontWeight: FontWeight.w900,
                  color: active ? const Color(0xFFFDE68A) : Colors.white70,
                  letterSpacing: 1.0,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                '14th Card',
                style: GoogleFonts.outfit(
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                  color: active
                      ? const Color(0xFFFDE68A).withValues(alpha: 0.8)
                      : Colors.white38,
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (onCardDeclared != null) {
      return DragTarget<Object>(
        onWillAcceptWithDetails: (_) => canAcceptDrop,
        onAcceptWithDetails: (details) {
          if (details.data is CardDragData) {
            onCardDeclared((details.data as CardDragData).card);
          } else if (details.data is Card) {
            onCardDeclared(details.data as Card);
          }
        },
        builder: (context, candidateData, rejectedData) {
          final isHovering = candidateData.isNotEmpty;
          return AnimatedContainer(
            duration: const Duration(milliseconds: 150),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              boxShadow: isHovering
                  ? [
                      BoxShadow(
                        color: const Color(0xFFFBBF24).withValues(alpha: 0.8),
                        blurRadius: 20,
                        spreadRadius: 4,
                      ),
                    ]
                  : null,
            ),
            child: buildSlotContainer(isHovering),
          );
        },
      );
    }

    return buildSlotContainer(false);
  }

  Widget _buildTopHudBar(
    BuildContext context,
    WidgetRef ref, {
    required dynamic tableState,
    required dynamic notifier,
    required String toastMessage,
    required bool isGameComplete,
    required bool isTournamentOver,
    required Card? wildJoker,
  }) {
    final size = MediaQuery.of(context).size;
    // Full-size header only from 1200 px; below that (tablets, small laptops)
    // the compact sizes keep the badges, message and buttons from colliding.
    final isDesktop = size.width >= 1200 && size.height >= 550;
    final isTablet = Responsive.isTablet(context) ||
        (size.width >= 768 && size.width < 1024);
    final isLockedJoker = tableState.gameSettings.isClosedJoker &&
        tableState.gameSettings.jokerMode != 'OPEN' &&
        !tableState.hasHumanOpenedJoker;

    if (MediaQuery.sizeOf(context).width < 720) {
      return CompactTableHeader(
        detail: tableState.gameSettings.gameMode,
        status: toastMessage,
        onMenu: () => _showMobileGameMenu(context, ref),
        banner: _buildMayaTurnBanner(context, ref, toastMessage: toastMessage),
      );
    }

    return Container(
      padding: EdgeInsets.only(
        top: MediaQuery.of(context).padding.top + (isDesktop ? 6 : 4),
        bottom: isDesktop ? 8 : 5,
        left: isDesktop ? 18 : 8,
        right: isDesktop ? 18 : 8,
      ),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0xFF09141A), Color(0xFF040A0D)],
        ),
        border: const Border(
          bottom: BorderSide(color: Color(0xFFD4AF37), width: 1.5),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.8),
            blurRadius: 10,
            offset: const Offset(0, 3),
          ),
          BoxShadow(
            color: const Color(0xFFD4AF37).withValues(alpha: 0.25),
            blurRadius: 4,
            offset: const Offset(0, 1),
          ),
        ],
      ),
      child: Row(
            children: [
              // Left: Title, Game mode badge, Mini Joker
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'MAYA AI RUMMY',
                    style: GoogleFonts.outfit(
                      fontSize: isDesktop ? 16.0 : (isTablet ? 14.0 : 12.0),
                      fontWeight: FontWeight.w900,
                      color: const Color(0xFFF2CA50),
                      letterSpacing: 0.8,
                    ),
                  ),
                  SizedBox(width: isDesktop ? 8 : 5),
                  Container(
                    padding: EdgeInsets.symmetric(
                      horizontal: isDesktop ? 8 : 5,
                      vertical: isDesktop ? 3.5 : 2,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFF222B32),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      tableState.gameSettings.isPointsRummy
                          ? (isDesktop || size.width >= 800 ? 'POINTS RUMMY' : 'PTS')
                          : (tableState.gameSettings.isDealsRummy
                              ? 'DEALS (${tableState.roundScores.length + 1}/2)'
                              : (isDesktop || size.width >= 800
                                  ? '${tableState.gameSettings.eliminationScore} POOL'
                                  : '${tableState.gameSettings.eliminationScore}P')),
                      style: GoogleFonts.jetBrainsMono(
                        fontSize: isDesktop ? 10.0 : 8.5,
                        fontWeight: FontWeight.w700,
                        color: const Color(0xFFD0C5AF),
                      ),
                    ),
                  ),
                  SizedBox(width: isDesktop ? 8 : 5),
                  _buildMiniWildJokerPill(wildJoker, isLockedJoker,
                      isDesktop: isDesktop),
                ],
              ),

              // Middle: status message, given only the space between the
              // two groups so it truncates instead of covering them.
              Expanded(
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: isDesktop ? 12 : 6),
                  child: Center(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: _buildMayaTurnBanner(context, ref,
                          toastMessage: toastMessage,
                          scale: isDesktop ? 1.25 : 1.12),
                    ),
                  ),
                ),
              ),

              // Right: Scorecard Button, Virtual Coins & Table rules pill
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const TableThemeButton(),
                  // Top Right Scorecard Button for Mid-Game / Round Review
                  InkWell(
                    onTap: () => _openScoreCard(context, ref),
                    borderRadius: BorderRadius.circular(16),
                    child: Container(
                      padding: EdgeInsets.symmetric(
                        horizontal: isDesktop ? 10 : 7,
                        vertical: isDesktop ? 5.5 : 3.5,
                      ),
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                          colors: [Color(0xFF2E2413), Color(0xFF181F26)],
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                        ),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(
                          color: const Color(0xFFF2CA50).withValues(alpha: 0.7),
                          width: 1.0,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.35),
                            blurRadius: 4,
                            offset: const Offset(0, 1),
                          ),
                        ],
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.table_chart_rounded,
                            size: isDesktop ? 14 : 11.5,
                            color: const Color(0xFFF2CA50),
                          ),
                          const SizedBox(width: 4),
                          Text(
                            'Scorecard',
                            style: GoogleFonts.cinzel(
                              fontSize: isDesktop ? 11.5 : 9.5,
                              fontWeight: FontWeight.w700,
                              color: const Color(0xFFF2CA50),
                              letterSpacing: 0.4,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  SizedBox(width: isDesktop ? 8 : 5),
                  // Top Right Game Logs Button
                  InkWell(
                    onTap: () => _openGameLogs(context, ref),
                    borderRadius: BorderRadius.circular(16),
                    child: Container(
                      padding: EdgeInsets.symmetric(
                        horizontal: isDesktop ? 10 : 7,
                        vertical: isDesktop ? 5.5 : 3.5,
                      ),
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                          colors: [Color(0xFF1E293B), Color(0xFF0F172A)],
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                        ),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(
                          color: const Color(0xFF60A5FA).withValues(alpha: 0.7),
                          width: 1.0,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.35),
                            blurRadius: 4,
                            offset: const Offset(0, 1),
                          ),
                        ],
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.history_edu_rounded,
                            size: isDesktop ? 14 : 11.5,
                            color: const Color(0xFF93C5FD),
                          ),
                          const SizedBox(width: 4),
                          Text(
                            'Logs',
                            style: GoogleFonts.outfit(
                              fontSize: isDesktop ? 11.5 : 9.5,
                              fontWeight: FontWeight.w700,
                              color: const Color(0xFFDBEAFE),
                              letterSpacing: 0.4,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  SizedBox(width: isDesktop ? 8 : 5),
                  // Top Right Settings Button to configure Timer, Drop Rules, Elimination
                  InkWell(
                    onTap: () => _openSettings(context, ref),
                    borderRadius: BorderRadius.circular(16),
                    child: Container(
                      padding: EdgeInsets.symmetric(
                        horizontal: isDesktop ? 10 : 7,
                        vertical: isDesktop ? 5.5 : 3.5,
                      ),
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                          colors: [Color(0xFF2E2413), Color(0xFF181F26)],
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                        ),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(
                          color: const Color(0xFFF2CA50).withValues(alpha: 0.5),
                          width: 1.0,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.35),
                            blurRadius: 4,
                            offset: const Offset(0, 1),
                          ),
                        ],
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.settings_outlined,
                            size: isDesktop ? 14 : 11.5,
                            color: const Color(0xFFF2CA50),
                          ),
                          const SizedBox(width: 4),
                          Text(
                            'Settings',
                            style: GoogleFonts.cinzel(
                              fontSize: isDesktop ? 11.5 : 9.5,
                              fontWeight: FontWeight.w700,
                              color: const Color(0xFFF2CA50),
                              letterSpacing: 0.4,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  SizedBox(width: isDesktop ? 8 : 5),
                  // Top Right Exit Button
                  InkWell(
                    onTap: () => _handleExitGame(context, ref),
                    borderRadius: BorderRadius.circular(16),
                    child: Container(
                      padding: EdgeInsets.symmetric(
                        horizontal: isDesktop ? 10 : 7,
                        vertical: isDesktop ? 5.5 : 3.5,
                      ),
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(
                          colors: [Color(0xFF3F1417), Color(0xFF1A0A0C)],
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                        ),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(
                          color: const Color(0xFFEF4444).withValues(alpha: 0.6),
                          width: 1.0,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.35),
                            blurRadius: 4,
                            offset: const Offset(0, 1),
                          ),
                        ],
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.logout_rounded,
                            size: isDesktop ? 14 : 11.5,
                            color: const Color(0xFFF87171),
                          ),
                          const SizedBox(width: 4),
                          Text(
                            'Exit',
                            style: GoogleFonts.outfit(
                              fontSize: isDesktop ? 11.5 : 9.5,
                              fontWeight: FontWeight.w700,
                              color: const Color(0xFFFCA5A5),
                              letterSpacing: 0.4,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
    );
  }

  Widget _buildMiniWildJokerPill(Card? wildJoker, bool isLocked,
      {bool isDesktop = false}) {
    String rankStr = '7';

    String suitStr = '♠';

    bool isRed = false;

    if (wildJoker != null) {
      if (wildJoker.isPrintedJoker) {
        rankStr = 'JKR';

        suitStr = '★';
      } else {
        switch (wildJoker.rank) {
          case Rank.ace:
            rankStr = 'A';
            break;

          case Rank.king:
            rankStr = 'K';
            break;

          case Rank.queen:
            rankStr = 'Q';
            break;

          case Rank.jack:
            rankStr = 'J';
            break;

          case Rank.ten:
            rankStr = '10';
            break;

          case Rank.nine:
            rankStr = '9';
            break;

          case Rank.eight:
            rankStr = '8';
            break;

          case Rank.seven:
            rankStr = '7';
            break;

          case Rank.six:
            rankStr = '6';
            break;

          case Rank.five:
            rankStr = '5';
            break;

          case Rank.four:
            rankStr = '4';
            break;

          case Rank.three:
            rankStr = '3';
            break;

          case Rank.two:
            rankStr = '2';
            break;

          default:
            rankStr = '7';
            break;
        }

        switch (wildJoker.suit) {
          case Suit.hearts:
            suitStr = '♥';

            isRed = true;

            break;

          case Suit.diamonds:
            suitStr = '♦';

            isRed = true;

            break;

          case Suit.clubs:
            suitStr = '♣';

            isRed = false;

            break;

          case Suit.spades:
            suitStr = '♠';

            isRed = false;

            break;

          default:
            suitStr = '♠';

            isRed = false;
        }
      }
    }

    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: isDesktop ? 11 : 8,
        vertical: isDesktop ? 4.5 : 3,
      ),
      decoration: BoxDecoration(
        color: const Color(0xFF222B32).withValues(alpha: 0.9),
        borderRadius: BorderRadius.circular(16),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.3),
            blurRadius: 4,
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'JOKER',
            style: GoogleFonts.outfit(
              fontSize: isDesktop ? 10.5 : 8.5,
              fontWeight: FontWeight.w800,
              color: const Color(0xFFD0C5AF),
              letterSpacing: 0.8,
            ),
          ),
          SizedBox(width: isDesktop ? 7 : 5),
          if (isLocked || wildJoker == null)
            Container(
              padding: EdgeInsets.symmetric(
                  horizontal: isDesktop ? 6 : 4, vertical: isDesktop ? 2 : 1),
              decoration: BoxDecoration(
                color: const Color(0xFF141D24),
                borderRadius: BorderRadius.circular(4),
                border: Border.all(color: Colors.white24, width: 0.6),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.lock_rounded,
                      size: isDesktop ? 11 : 8.5,
                      color: const Color(0xFFF2CA50)),
                  const SizedBox(width: 2),
                  Text(
                    'LOCKED',
                    style: TextStyle(
                      fontSize: isDesktop ? 9.5 : 7.5,
                      color: const Color(0xFFF2CA50),
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
            )
          else
            Container(
              padding: EdgeInsets.symmetric(
                  horizontal: isDesktop ? 6 : 4, vertical: isDesktop ? 2 : 1),
              decoration: BoxDecoration(
                color: const Color(0xFFFAF7F2),
                borderRadius: BorderRadius.circular(3),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.25),
                    blurRadius: 2,
                  ),
                ],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    rankStr,
                    style: GoogleFonts.outfit(
                      fontSize: isDesktop ? 12 : 10,
                      fontWeight: FontWeight.w900,
                      color: isRed
                          ? const Color(0xFFB91C1C)
                          : const Color(0xFF141D24),
                      height: 1.0,
                    ),
                  ),
                  const SizedBox(width: 1),
                  Text(
                    suitStr,
                    style: TextStyle(
                      fontSize: isDesktop ? 11 : 9,
                      color: isRed
                          ? const Color(0xFFB91C1C)
                          : const Color(0xFF141D24),
                      height: 1.0,
                    ),
                  ),
                ],
              ),
            ),
          SizedBox(width: isDesktop ? 6 : 4),
          Icon(
            Icons.workspace_premium_rounded,
            size: isDesktop ? 16 : 13,
            color: const Color(0xFFF2CA50),
          ),
        ],
      ),
    );
  }

  // --- Bottom Player Hand Dock ---

  Widget _buildBottomPlayerDock(
    BuildContext context,
    WidgetRef ref, {
    required dynamic tableState,
    required dynamic notifier,
    required List<CardGroup> cardGroups,
    required bool isHumanTurn,
    required bool isDiscardPhase,
    required bool canDrop,
    required int dropPenalty,
    required bool canDiscard,
    required bool canDeclare,
    required bool isGameComplete,
    required bool isTournamentOver,
    required int nextDealNumber,
  }) {
    final uiState = ref.watch(gameUIProvider);

    final size = MediaQuery.of(context).size;

    final isDesktop = Responsive.isDesktop(context) || size.width >= 1024;

    final isTablet = Responsive.isTablet(context) ||
        (size.width >= 768 && size.width < 1024);

    final isPortrait =
        MediaQuery.of(context).orientation == Orientation.portrait;

    final isMobileLandscape = !isPortrait && !isDesktop;

    final displayScore = (isHumanTurn &&
            isDiscardPhase &&
            tableState.selectedCard != null &&
            notifier.remainingCardsFormValidDeclaration)
        ? 0
        : tableState.currentScore;

    if (isMobileLandscape) {
      return Container(
        padding: const EdgeInsets.symmetric(
          horizontal: 8,
          vertical: 2,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            PlayerHand(
              cardGroups: cardGroups,
              wildJokerCard: notifier.effectiveHumanWildJoker,
              selectedCard: tableState.selectedCard,
              selectedCards: tableState.selectedCards,
              isDiscardPhase: isHumanTurn && isDiscardPhase,
              onCardTap: (card) => notifier.selectCard(card),
              onCardMoved: (card, fromGroupId, toGroupId) {
                notifier.moveCardBetweenGroups(
                  card,
                  fromGroupId,
                  toGroupId,
                  cardGroups
                      .firstWhere((g) => g.id == toGroupId,
                          orElse: () => cardGroups.first)
                      .cards
                      .length,
                );
              },
              onCardMovedToIndex: (card, fromGroupId, toGroupId, insertIndex) {
                notifier.moveCardBetweenGroups(
                    card, fromGroupId, toGroupId, insertIndex);
              },
              onCardReordered: (groupId, oldIndex, newIndex) {
                notifier.moveCardWithinGroup(groupId, oldIndex, newIndex);
              },
              onCardMovedToNewGroup: (card, fromGroupId) {
                notifier.moveCardToNewGroup(card, fromGroupId);
              },
              onCardDragStarted: (card, groupId) {
                ref.read(gameUIProvider.notifier).startDrag(card, groupId);
              },
              onDragEnded: () {
                ref.read(gameUIProvider.notifier).endDrag();
              },
              onDiscard: (card) {
                if (isHumanTurn && isDiscardPhase) {
                  notifier.discardCard(card);
                }
              },
            ),
            const SizedBox(height: 2),
            RoyalLifeChecklistBar(
              hasFirstLife: notifier.hasHumanLife,
              hasSecondLife: notifier.hasHumanSecondLife,
              points: displayScore,
              isMyTurn: isHumanTurn,
              turnSeconds: tableState.gameSettings.turnTimerSeconds == 0 ? null : tableState.turnSecondsRemaining,
            ),
          ],
        ),
      );
    }

    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: isDesktop ? 18 : 10,
        vertical: isDesktop ? 4 : 2,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Bottom Controls + Hand Rack Row

          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              // Left Thumb Controls: Drop, Sort Hand

              _buildLeftThumbControls(
                context,
                ref,
                canDrop: canDrop,
                dropPenalty: dropPenalty,
                notifier: notifier,
                isDesktop: isDesktop,
                isTablet: isTablet,
              ),

              // Center Hand Rack

              Expanded(
                child: PlayerHand(
                  cardGroups: cardGroups,
                  wildJokerCard: notifier.effectiveHumanWildJoker,
                  selectedCard: tableState.selectedCard,
                  isDiscardPhase: isHumanTurn && isDiscardPhase,
                  onCardTap: (card) => notifier.selectCard(card),
                  onCardMoved: (card, fromGroupId, toGroupId) {
                    notifier.moveCardBetweenGroups(
                      card,
                      fromGroupId,
                      toGroupId,
                      cardGroups
                          .firstWhere((g) => g.id == toGroupId,
                              orElse: () => cardGroups.first)
                          .cards
                          .length,
                    );
                  },
                  onCardMovedToIndex:
                      (card, fromGroupId, toGroupId, insertIndex) {
                    notifier.moveCardBetweenGroups(
                        card, fromGroupId, toGroupId, insertIndex);
                  },
                  onCardReordered: (groupId, oldIndex, newIndex) {
                    notifier.moveCardWithinGroup(groupId, oldIndex, newIndex);
                  },
                  onCardMovedToNewGroup: (card, fromGroupId) {
                    notifier.moveCardToNewGroup(card, fromGroupId);
                  },
                  onCardDragStarted: (card, groupId) {
                    ref.read(gameUIProvider.notifier).startDrag(card, groupId);
                  },
                  onDragEnded: () {
                    ref.read(gameUIProvider.notifier).endDrag();
                  },
                  onDiscard: (card) {
                    if (isHumanTurn && isDiscardPhase) {
                      notifier.discardCard(card);
                    }
                  },
                ),
              ),

              // Right Thumb Controls: Group, Discard, Declare (or Scorecard, Next Deal when complete)

              _buildRightThumbControls(
                context,
                ref,
                notifier: notifier,
                tableState: tableState,
                uiState: uiState,
                canDiscard: canDiscard,
                canDeclare: canDeclare,
                isGameComplete: isGameComplete,
                isTournamentOver: isTournamentOver,
                nextDealNumber: nextDealNumber,
                isDesktop: isDesktop,
                isTablet: isTablet,
              ),
            ],
          ),

          SizedBox(height: isDesktop ? 4 : 2),

          // Meld Status Bar directly BELOW cards

          RoyalLifeChecklistBar(
            hasFirstLife: notifier.hasHumanLife,
            hasSecondLife: notifier.hasHumanSecondLife,
            points: displayScore,
            isMyTurn: isHumanTurn,
            turnSeconds: tableState.gameSettings.turnTimerSeconds == 0 ? null : tableState.turnSecondsRemaining,
          ),
        ],
      ),
    );
  }

  // --- Left Thumb Controls (Drop, Sort Hand) ---

  // --- Left Thumb Controls (Drop, Sort Hand, AI Group) - Royal Casino Theme ---
  Widget _buildLeftThumbControls(
    BuildContext context,
    WidgetRef ref, {
    required bool canDrop,
    required int dropPenalty,
    required dynamic notifier,
    bool isDesktop = false,
    bool isTablet = false,
  }) {
    final double padH = isDesktop ? 18.0 : (isTablet ? 14.0 : 10.0);
    final double padV = isDesktop ? 11.0 : (isTablet ? 9.0 : 7.0);
    final double iconSize = isDesktop ? 19.0 : (isTablet ? 16.0 : 14.0);
    final double fontSize = isDesktop ? 14.0 : (isTablet ? 12.0 : 10.5);
    final double gap = isDesktop ? 9.0 : 6.0;

    return Padding(
      padding: EdgeInsets.only(right: isDesktop ? 10 : 6, bottom: 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // 1. Drop Button (Royal Crimson/Bronze Theme)
          InkWell(
            onTap: canDrop ? () => _handleDrop(context, ref) : null,
            borderRadius: BorderRadius.circular(10),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 150),
              padding: EdgeInsets.symmetric(horizontal: padH, vertical: padV),
              decoration: BoxDecoration(
                gradient: canDrop
                    ? const LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [Color(0xFFB91C1C), Color(0xFF7F1D1D)],
                      )
                    : null,
                color: canDrop ? null : const Color(0xFF1B2228),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: canDrop
                      ? const Color(0xFFFCA5A5)
                      : const Color(0x66D4AF37),
                  width: canDrop ? 1.6 : 1.0,
                ),
                boxShadow: [
                  BoxShadow(
                    color: canDrop
                        ? const Color(0xFFDC2626).withValues(alpha: 0.6)
                        : Colors.black.withValues(alpha: 0.4),
                    blurRadius: canDrop ? 10 : 4,
                    offset: const Offset(0, 2),
                  ),
                ],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.flag_rounded,
                    size: iconSize,
                    color: canDrop
                        ? const Color(0xFFFFF1F2)
                        : const Color(0xFF94A3B8),
                  ),
                  const SizedBox(width: 5),
                  Text(
                    'Drop ($dropPenalty)',
                    style: GoogleFonts.outfit(
                      color: canDrop
                          ? const Color(0xFFFFF1F2)
                          : const Color(0xFF94A3B8),
                      fontSize: fontSize,
                      fontWeight: canDrop ? FontWeight.w900 : FontWeight.w700,
                    ),
                  ),
                ],
              ),
            ),
          ),
          SizedBox(height: gap),

          // 2. Sort Button (Ascending Suit Order - Royal Emerald/Gold Theme)
          InkWell(
            onTap: () => notifier.sortHandAscending(),
            borderRadius: BorderRadius.circular(10),
            child: Container(
              padding: EdgeInsets.symmetric(horizontal: padH, vertical: padV),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0xFF15803D), Color(0xFF0E4B24)],
                ),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: const Color(0xFF86EFAC),
                  width: 1.6,
                ),
                boxShadow: [
                  BoxShadow(
                    color: const Color(0xFF16A34A).withValues(alpha: 0.6),
                    blurRadius: 10,
                    offset: const Offset(0, 2),
                  ),
                ],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.swap_vert_rounded,
                      size: iconSize, color: const Color(0xFFDCFCE7)),
                  const SizedBox(width: 5),
                  Text(
                    'Sort Hand',
                    style: GoogleFonts.outfit(
                      color: const Color(0xFFDCFCE7),
                      fontSize: fontSize,
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                ],
              ),
            ),
          ),
          SizedBox(height: gap),

          // 3. Dedicated AI Group Button (Smart Auto-Melder - Royal Amethyst/Gold Theme)
          InkWell(
            onTap: () => notifier.autoGroupHand(),
            borderRadius: BorderRadius.circular(10),
            child: Container(
              padding: EdgeInsets.symmetric(horizontal: padH, vertical: padV),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0xFF7C3AED), Color(0xFF4C1D95)],
                ),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: const Color(0xFFF2CA50),
                  width: 1.8,
                ),
                boxShadow: [
                  BoxShadow(
                    color: const Color(0xFF7C3AED).withValues(alpha: 0.7),
                    blurRadius: 10,
                    offset: const Offset(0, 2),
                  ),
                  BoxShadow(
                    color: const Color(0xFFF2CA50).withValues(alpha: 0.4),
                    blurRadius: 6,
                  ),
                ],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.auto_awesome_rounded,
                      size: iconSize, color: const Color(0xFFFDE68A)),
                  const SizedBox(width: 5),
                  Text(
                    'AI Group',
                    style: GoogleFonts.outfit(
                      color: const Color(0xFFFDE68A),
                      fontSize: fontSize,
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  // --- Right Thumb Controls (Group, Discard, Declare Hand) - Royal Casino Theme ---
  Widget _buildRightThumbControls(
    BuildContext context,
    WidgetRef ref, {
    required dynamic notifier,
    required dynamic tableState,
    required GameUIState uiState,
    required bool canDiscard,
    required bool canDeclare,
    required bool isGameComplete,
    required bool isTournamentOver,
    required int nextDealNumber,
    bool isDesktop = false,
    bool isTablet = false,
  }) {
    final double padH = isDesktop ? 18.0 : (isTablet ? 14.0 : 10.0);
    final double padV = isDesktop ? 11.0 : (isTablet ? 9.0 : 7.0);
    final double iconSize = isDesktop ? 19.0 : (isTablet ? 16.0 : 14.0);
    final double fontSize = isDesktop ? 14.0 : (isTablet ? 12.0 : 10.5);
    final double declareFontSize = isDesktop ? 14.5 : (isTablet ? 13.0 : 11.5);
    final double declarePadH = isDesktop ? 26.0 : (isTablet ? 20.0 : 16.0);
    final double gap = isDesktop ? 9.0 : 6.0;
    final bool isHumanTurn = notifier.isHumanTurn;
    final bool isDiscardPhase = notifier.isDiscardPhase;
    final isFinishButtonActive =
        canDeclare || (isHumanTurn && isDiscardPhase && uiState.isDragging);
    final canAcceptFinishDrop =
        (isHumanTurn && isDiscardPhase && !tableState.isRoundOver) ||
            tableState.isAwaitingHumanDeclarationShow;

    if (isGameComplete) {
      return Padding(
        padding: EdgeInsets.only(left: isDesktop ? 10 : 6, bottom: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            InkWell(
              onTap: () {
                if (isTournamentOver) {
                  notifier.resetTournament();
                } else {
                  _checkTournamentStatus(context, ref);
                }
              },
              borderRadius: BorderRadius.circular(10),
              child: Container(
                padding: EdgeInsets.symmetric(
                    horizontal: declarePadH, vertical: padV + 2),
                decoration: BoxDecoration(
                  gradient: const LinearGradient(
                    colors: [
                      Color(0xFFF2CA50),
                      Color(0xFFD4AF37),
                      Color(0xFFAA771C)
                    ],
                  ),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: Colors.white, width: 1.5),
                  boxShadow: [
                    BoxShadow(
                      color: const Color(0xFFF2CA50).withValues(alpha: 0.6),
                      blurRadius: 10,
                      offset: const Offset(0, 3),
                    ),
                  ],
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      isTournamentOver
                          ? Icons.emoji_events_rounded
                          : Icons.play_arrow_rounded,
                      size: iconSize + 2,
                      color: const Color(0xFF241A00),
                    ),
                    const SizedBox(width: 5),
                    Text(
                      isTournamentOver
                          ? 'New Tournament'
                          : 'Deal Next Round (#$nextDealNumber)',
                      style: GoogleFonts.outfit(
                        color: const Color(0xFF241A00),
                        fontSize: declareFontSize,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 8),
            InkWell(
              onTap: () => _openScoreCard(context, ref),
              borderRadius: BorderRadius.circular(10),
              child: Container(
                padding: EdgeInsets.symmetric(
                    horizontal: isDesktop ? 14 : 10, vertical: padV + 2),
                decoration: BoxDecoration(
                  color: const Color(0xFF182128),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                      color: const Color(0xFFF2CA50).withValues(alpha: 0.5),
                      width: 1.0),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.leaderboard_rounded,
                        size: 16, color: Color(0xFFFDE68A)),
                    const SizedBox(width: 4),
                    Text(
                      'Scorecard',
                      style: GoogleFonts.outfit(
                        color: const Color(0xFFFDE68A),
                        fontSize: fontSize,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      );
    }

    return Padding(
      padding: EdgeInsets.only(left: isDesktop ? 10 : 6, bottom: 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Top Row: Group + Discard
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 1. Group Button (Groups selected cards - Royal Sapphire/Gold Theme)
              InkWell(
                onTap: () => notifier.groupSelectedCards(),
                borderRadius: BorderRadius.circular(10),
                child: Container(
                  padding:
                      EdgeInsets.symmetric(horizontal: padH, vertical: padV),
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [Color(0xFF2563EB), Color(0xFF1E40AF)],
                    ),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: const Color(0xFF93C5FD),
                      width: 1.6,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: const Color(0xFF2563EB).withValues(alpha: 0.6),
                        blurRadius: 10,
                        offset: const Offset(0, 2),
                      ),
                    ],
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.layers_rounded,
                          size: iconSize, color: const Color(0xFFEFF6FF)),
                      const SizedBox(width: 5),
                      Text(
                        'Group',
                        style: GoogleFonts.outfit(
                          color: const Color(0xFFEFF6FF),
                          fontSize: fontSize,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              SizedBox(width: isDesktop ? 8 : 5),

              // 2. Discard Button (Royal Amber/Gold Theme with DragTarget support)
              DragTarget<Object>(
                onWillAcceptWithDetails: (_) =>
                    isHumanTurn && isDiscardPhase && !tableState.isRoundOver,
                onAcceptWithDetails: (details) {
                  Card? droppedCard;
                  if (details.data is CardDragData) {
                    droppedCard = (details.data as CardDragData).card;
                  } else if (details.data is Card) {
                    droppedCard = details.data as Card;
                  }
                  if (droppedCard != null) {
                    notifier.discardCard(droppedCard);
                  }
                },
                builder: (context, candidateData, rejectedData) {
                  final isHovering = candidateData.isNotEmpty;
                  final active = canDiscard ||
                      isHovering ||
                      (isHumanTurn && isDiscardPhase && uiState.isDragging);
                  return InkWell(
                    onTap: canDiscard ? () => notifier.discardSelectedCard() : null,
                    borderRadius: BorderRadius.circular(10),
                    child: Container(
                      padding: EdgeInsets.symmetric(
                        horizontal: isDesktop ? 20 : 12,
                        vertical: padV,
                      ),
                      decoration: BoxDecoration(
                        gradient: active
                            ? const LinearGradient(
                                colors: [Color(0xFFF59E0B), Color(0xFFD97706)],
                              )
                            : null,
                        color: active ? null : const Color(0xFF1B2228),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: isHovering
                              ? const Color(0xFFFFFBEB)
                              : (active
                                  ? const Color(0xFFFDE68A)
                                  : const Color(0x66D4AF37)),
                          width: active ? 1.8 : 1.0,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: active
                                ? const Color(0xFFF59E0B).withValues(
                                    alpha: isHovering ? 0.95 : 0.7)
                                : Colors.black.withValues(alpha: 0.4),
                            blurRadius: active ? (isHovering ? 14 : 10) : 4,
                            offset: const Offset(0, 2),
                          ),
                        ],
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.arrow_upward_rounded,
                            size: iconSize,
                            color: active
                                ? const Color(0xFF1F1200)
                                : const Color(0xFF94A3B8),
                          ),
                          const SizedBox(width: 4),
                          Text(
                            isHovering ? 'Drop to Discard' : 'Discard',
                            style: GoogleFonts.outfit(
                              color: active
                                  ? const Color(0xFF1F1200)
                                  : const Color(0xFF94A3B8),
                              fontSize: fontSize,
                              fontWeight:
                                  active ? FontWeight.w900 : FontWeight.w700,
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
          SizedBox(height: gap),

          // 3. Declare Hand (or Submit Show) Full Width Button (Royal Gold Trophy Theme + DragTarget)
          DragTarget<Object>(
            onWillAcceptWithDetails: (_) => canAcceptFinishDrop,
            onAcceptWithDetails: (details) {
              Card? droppedCard;
              if (details.data is CardDragData) {
                droppedCard = (details.data as CardDragData).card;
              } else if (details.data is Card) {
                droppedCard = details.data as Card;
              }
              if (tableState.isAwaitingHumanDeclarationShow) {
                _handleSubmitDeclarationShow(context, ref);
              } else {
                _handleDiscardAndDeclare(context, ref, finishCard: droppedCard);
              }
            },
            builder: (context, candidateData, rejectedData) {
              final isHovering = candidateData.isNotEmpty;
              final active = canDeclare || isHovering || isFinishButtonActive;
              return InkWell(
                onTap: canDeclare
                    ? () {
                        if (tableState.isAwaitingHumanDeclarationShow) {
                          _handleSubmitDeclarationShow(context, ref);
                        } else {
                          _handleDiscardAndDeclare(context, ref);
                        }
                      }
                    : null,
                borderRadius: BorderRadius.circular(10),
                child: Container(
                  padding: EdgeInsets.symmetric(
                    horizontal: declarePadH,
                    vertical: padV + 2,
                  ),
                  decoration: BoxDecoration(
                    gradient: active
                        ? const LinearGradient(
                            colors: [
                              Color(0xFFF59E0B),
                              Color(0xFFD97706),
                              Color(0xFFB45309)
                            ],
                          )
                        : null,
                    color: active ? null : const Color(0xFF1B2228),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: active
                          ? const Color(0xFFFEF08A)
                          : const Color(0x66D4AF37),
                      width: active ? 2.0 : 1.0,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: active
                            ? const Color(0xFFF59E0B)
                                .withValues(alpha: isHovering ? 0.95 : 0.7)
                            : Colors.black.withValues(alpha: 0.4),
                        blurRadius: active ? (isHovering ? 16 : 12) : 4,
                        offset: const Offset(0, 3),
                      ),
                      if (active)
                        BoxShadow(
                          color: const Color(0xFFD4AF37).withValues(alpha: 0.5),
                          blurRadius: 6,
                        ),
                    ],
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.emoji_events_rounded,
                        size: iconSize + 2,
                        color: active
                            ? const Color(0xFF241A00)
                            : const Color(0xFF94A3B8),
                      ),
                      const SizedBox(width: 5),
                      Text(
                        tableState.isAwaitingHumanDeclarationShow
                            ? 'Declare Hand (${tableState.currentScore}p)'
                            : (notifier.remainingCardsFormValidDeclaration
                                ? 'Declare Hand (0 pts)'
                                : 'Declare Hand'),
                        style: GoogleFonts.outfit(
                          color: active
                              ? const Color(0xFF241A00)
                              : const Color(0xFF94A3B8),
                          fontSize: declareFontSize,
                          fontWeight:
                              active ? FontWeight.w900 : FontWeight.w700,
                          letterSpacing: 0.4,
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
  }

  Widget _buildRoundCompleteBar(
    BuildContext context,
    WidgetRef ref, {
    required bool isDesktop,
    required bool isTournamentOver,
    required int nextDealNumber,
  }) {
    final notifier = ref.read(gameTableProvider.notifier);

    return Center(
      child: ConstrainedBox(
        constraints:
            BoxConstraints(maxWidth: isDesktop ? 860 : double.infinity),
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: isDesktop ? 16 : 10,
            vertical: isDesktop ? 5 : 3,
          ),
          child: Row(
            children: [
              // Scorecard Button

              Expanded(
                flex: 1,
                child: InkWell(
                  onTap: () => _openScoreCard(context, ref),
                  borderRadius: BorderRadius.circular(10),
                  child: Container(
                    padding: EdgeInsets.symmetric(vertical: isDesktop ? 9 : 7),
                    decoration: BoxDecoration(
                      color: const Color(0xFF0F172A),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                          color: AppColors.accent.withValues(alpha: 0.5)),
                    ),
                    child: const Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(Icons.table_chart_outlined,
                            size: 14, color: AppColors.accent),
                        SizedBox(width: 4),
                        Text(
                          'Scorecard',
                          style: TextStyle(
                            color: AppColors.accent,
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),

              const SizedBox(width: 6),

              // Group Button (inspect hand grouping)

              InkWell(
                onTap: () => notifier.autoGroupHand(),
                borderRadius: BorderRadius.circular(10),
                child: Container(
                  padding: EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: isDesktop ? 9 : 7,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFF042F2E),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                        color: const Color(0xFF00E5FF).withValues(alpha: 0.5)),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.auto_awesome,
                          size: 13, color: Color(0xFF00E5FF)),
                      SizedBox(width: 4),
                      Text(
                        'Group',
                        style: TextStyle(
                          color: Color(0xFF00E5FF),
                          fontSize: 10,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                ),
              ),

              const SizedBox(width: 6),

              // Primary Action: Next Deal or New Tournament

              Expanded(
                flex: 2,
                child: InkWell(
                  onTap: () {
                    if (isTournamentOver) {
                      notifier.resetTournament();
                    } else {
                      _checkTournamentStatus(context, ref);
                    }
                  },
                  borderRadius: BorderRadius.circular(10),
                  child: Container(
                    padding: EdgeInsets.symmetric(vertical: isDesktop ? 9 : 7),
                    decoration: BoxDecoration(
                      gradient: isTournamentOver
                          ? const LinearGradient(
                              colors: [Color(0xFFE11D48), Color(0xFFF43F5E)],
                            )
                          : const LinearGradient(
                              colors: [Color(0xFFF59E0B), Color(0xFF10B981)],
                            ),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: isTournamentOver
                            ? const Color(0xFFFDA4AF)
                            : const Color(0xFFFDE68A),
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: (isTournamentOver
                                  ? const Color(0xFFE11D48)
                                  : const Color(0xFF10B981))
                              .withValues(alpha: 0.35),
                          blurRadius: 8,
                          offset: const Offset(0, 2),
                        ),
                      ],
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          isTournamentOver
                              ? Icons.restart_alt_rounded
                              : Icons.play_arrow_rounded,
                          size: 17,
                          color: Colors.black,
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            isTournamentOver
                                ? 'Start New Tournament'
                                : 'Deal Next Round (#$nextDealNumber)',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.black,
                              fontSize: 11.5,
                              fontWeight: FontWeight.w900,
                              letterSpacing: 0.2,
                            ),
                          ),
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
    );
  }

  void _openScoreCard(BuildContext context, WidgetRef ref) {
    final tableState = ref.read(gameTableProvider);

    final notifier = ref.read(gameTableProvider.notifier);

    final isRoundComplete = notifier.isGameComplete;

    final isTournamentOver = tableState.isTournamentOver;

    showDialog(
      context: context,
      builder: (ctx) {
        return ScoreCardModal(
          roundScores: tableState.roundScores,
          totalHumanScore: tableState.totalHumanScore,
          totalAiScore: tableState.totalAiScore,
          eliminationScore: tableState.gameSettings.eliminationScore,
          isHumanEliminated: tableState.isHumanEliminated,
          isAiEliminated: tableState.isAiEliminated,
          isRoundComplete: isRoundComplete,
          onClose: () => Navigator.of(ctx).pop(),
          onResetTournament: () {
            Navigator.of(ctx).pop();

            notifier.resetTournament();
          },
          onNextDeal: (isRoundComplete && !isTournamentOver)
              ? () {
                  Navigator.of(ctx).pop();

                  _checkTournamentStatus(context, ref);
                }
              : null,
          onViewLogs: () => _openGameLogs(context, ref),
          gameMode: tableState.gameSettings.gameMode,
        );
      },
    );
  }

  void _openGameLogs(BuildContext context, WidgetRef ref) {
    final tableState = ref.read(gameTableProvider);
    final notifier = ref.read(gameTableProvider.notifier);

    GameLogsModal.show(
      context,
      logs: tableState.actionLogs,
      totalRounds:
          tableState.roundScores.length + (tableState.isRoundOver ? 0 : 1),
      onDownloadLogs: ({int? roundNumber, bool asJson = true}) {
        notifier.downloadLogs(roundNumber: roundNumber, asJson: asJson);
      },
      onGetLogsText: ({int? roundNumber}) {
        return notifier.getLogsText(roundNumber: roundNumber);
      },
    );
  }

  void _openSettings(BuildContext context, WidgetRef ref) {
    final tableState = ref.read(gameTableProvider);
    final notifier = ref.read(gameTableProvider.notifier);
    final isTournamentOver = tableState.isTournamentOver;
    // Settings cannot be edited after tournament starts
    final isTournamentActive = !isTournamentOver;

    showDialog(
      context: context,
      builder: (ctx) {
        return GameSettingsModal(
          currentSettings: tableState.gameSettings,
          isReadOnly: isTournamentActive,
          onSave: (newSettings) {
            if (isTournamentActive) return;
            notifier.updateSettings(newSettings);
            ref
                .read(homeProvider.notifier)
                .setTurnTimer(newSettings.turnTimerSeconds);
            ref.read(homeProvider.notifier).setJokerMode(newSettings.jokerMode);
          },
          onClose: () => Navigator.of(ctx).pop(),
        );
      },
    );
  }

  Future<void> _handleExitGame(BuildContext context, WidgetRef ref) async {
    final tableState = ref.read(gameTableProvider);
    final isTournamentOver = tableState.isTournamentOver;

    if (!isTournamentOver) {
      final shouldExit = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: const Color(0xFF141E18),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: const BorderSide(color: Color(0xFFEF4444), width: 1.2),
          ),
          title: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(
                  color: const Color(0xFFEF4444).withValues(alpha: 0.2),
                  shape: BoxShape.circle,
                ),
                child: const Icon(Icons.logout_rounded, color: Color(0xFFEF4444), size: 20),
              ),
              const SizedBox(width: 10),
              const Text(
                'Exit Game?',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
          content: const Text(
            'Your active tournament will be terminated and unsaved progress will be lost. Do you wish to leave the table?',
            style: TextStyle(
              color: AppColors.textSecondary,
              fontSize: 13.5,
              height: 1.4,
            ),
          ),
          actionsPadding: const EdgeInsets.only(right: 16, bottom: 16, left: 16),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text(
                'Stay & Play',
                style: TextStyle(
                  color: AppColors.textMuted,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            ElevatedButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFDC2626),
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
              ),
              child: const Text(
                'Exit to Lobby',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
              ),
            ),
          ],
        ),
      );

      if (shouldExit != true) return;
    }

    if (!context.mounted) return;
    ref.read(gameTableProvider.notifier).cancelTurnTimer();
    if (Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    } else {
      context.go('/');
    }
    unawaited(AdsService.instance.maybeShowInterstitial());
  }

  void _handleDiscardAndDeclare(BuildContext context, WidgetRef ref,
      {Card? finishCard}) {
    final notifier = ref.read(gameTableProvider.notifier);
    if (!notifier.canFinishWith(finishCard ?? ref.read(gameTableProvider).selectedCard)) return;
    final openJoker = notifier.wildJokerCard;
    final result = notifier.discardAndDeclareSelectedCard(finishCard);
    final tableState = ref.read(gameTableProvider);
    final roundScore = tableState.roundScores.isNotEmpty
        ? tableState.roundScores.last
        : null;

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        return DeclarationResultModal(
          result: result,
          openJoker: openJoker,
          roundScore: roundScore,
          onDismiss: () {
            Navigator.of(ctx).pop();
          },
          onNewGame: () async {
            Navigator.of(ctx).pop();
            if (context.mounted) _checkTournamentStatus(context, ref);
          },
          onViewScoreCard: () {
            Navigator.of(ctx).pop();
            _openScoreCard(context, ref);
          },
        );
      },
    );
  }

  void _showOpponentDeclarationModal(BuildContext context, WidgetRef ref) {
    final tableState = ref.read(gameTableProvider);
    final botPartition = tableState.botDeclarationResult;
    if (botPartition == null) return;

    OpponentDeclarationModal.show(
      context: context,
      declarerName: 'Maya (AI Host)',
      botDeclarationResult: botPartition,
      finishCard: tableState.botDiscardCard,
      wildJoker: ref.read(gameTableProvider.notifier).wildJokerCard,
      onRearrange: () {
        Navigator.of(context).pop();
      },
      onDeclareFinalHand: () {
        Navigator.of(context).pop();
        _handleSubmitDeclarationShow(context, ref);
      },
    );
  }

  void _handleSubmitDeclarationShow(BuildContext context, WidgetRef ref) {
    final notifier = ref.read(gameTableProvider.notifier);

    final tableState = ref.read(gameTableProvider);

    final currentDeadwood = tableState.currentScore;

    // Check if an even lower optimal score exists with HandPartitioner

    final allCards = notifier.allGroupedCards();

    final optimalPartition =
        HandPartitioner.findBestPartition(allCards, notifier.wildJokerCard);

    final optimalDeadwood = optimalPartition.penaltyScore;

    void executeSubmit() {
      notifier.submitHumanDeclarationShow();

      final updatedState = ref.read(gameTableProvider);

      final humanScore = updatedState.currentScore;

      final isBotWinner = (updatedState.roundScores.isNotEmpty &&
          updatedState.roundScores.last.aiScore == 0);

      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (ctx) {
          return Dialog(
            backgroundColor: Colors.transparent,
            insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 500),
              child: Container(
                decoration: BoxDecoration(
                  gradient: const LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Color(0xFF14241C),
                      Color(0xFF0F1B15),
                      Color(0xFF09120E),
                    ],
                  ),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(
                    color: const Color(0xFFD4AF37),
                    width: 1.5,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.7),
                      blurRadius: 25,
                      offset: const Offset(0, 10),
                    ),
                    BoxShadow(
                      color: const Color(0xFFD4AF37).withValues(alpha: 0.2),
                      blurRadius: 15,
                    ),
                  ],
                ),
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // Header
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(8),
                            decoration: const BoxDecoration(
                              shape: BoxShape.circle,
                              gradient: LinearGradient(
                                colors: [Color(0xFFFEF08A), Color(0xFFD4AF37)],
                              ),
                            ),
                            child: Icon(
                              isBotWinner ? Icons.emoji_events_rounded : Icons.celebration_rounded,
                              color: const Color(0xFF241A00),
                              size: 22,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Round ${updatedState.roundScores.length} Complete!',
                                  style: GoogleFonts.outfit(
                                    fontSize: 18,
                                    fontWeight: FontWeight.w800,
                                    color: const Color(0xFFFEF08A),
                                  ),
                                ),
                                Text(
                                  isBotWinner
                                      ? 'Maya Bot declared a valid show (0 pts)'
                                      : 'You won by default (0 pts)!',
                                  style: GoogleFonts.outfit(
                                    fontSize: 12,
                                    color: Colors.white70,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),

                      // Final Hand Deadwood Score Box
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: const Color(0x4D000000),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: isBotWinner
                                ? const Color(0xFFF59E0B).withValues(alpha: 0.5)
                                : const Color(0xFF4ADE80).withValues(alpha: 0.5),
                          ),
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Your Final Hand Penalty:',
                                  style: GoogleFonts.outfit(
                                    fontSize: 11,
                                    color: Colors.white70,
                                  ),
                                ),
                                Text(
                                  '$humanScore PTS',
                                  style: GoogleFonts.outfit(
                                    fontSize: 20,
                                    fontWeight: FontWeight.w900,
                                    color: humanScore == 0
                                        ? const Color(0xFF4ADE80)
                                        : const Color(0xFFF59E0B),
                                  ),
                                ),
                              ],
                            ),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                Text(
                                  'Maya Bot Score:',
                                  style: GoogleFonts.outfit(
                                    fontSize: 11,
                                    color: Colors.white70,
                                  ),
                                ),
                                Text(
                                  isBotWinner ? '0 PTS (Winner)' : '${updatedState.roundScores.last.aiScore} PTS',
                                  style: GoogleFonts.outfit(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w800,
                                    color: isBotWinner
                                        ? const Color(0xFF4ADE80)
                                        : const Color(0xFFF87171),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),

                      // Cumulative Scores
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                        decoration: BoxDecoration(
                          color: const Color(0x33000000),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: const Color(0x22D4AF37)),
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              'Your Total: ${updatedState.totalHumanScore} pts',
                              style: GoogleFonts.outfit(
                                color: const Color(0xFFFEF08A),
                                fontWeight: FontWeight.w700,
                                fontSize: 12,
                              ),
                            ),
                            Text(
                              'Maya Total: ${updatedState.totalAiScore} pts',
                              style: GoogleFonts.outfit(
                                color: Colors.white70,
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 18),

                      // Actions
                      Row(
                        children: [
                          TextButton.icon(
                            icon: const Icon(Icons.table_chart_rounded, size: 16),
                            style: TextButton.styleFrom(
                              foregroundColor: const Color(0xFFFEF08A),
                            ),
                            onPressed: () {
                              Navigator.of(ctx).pop();
                              _openScoreCard(context, ref);
                            },
                            label: const Text('Scorecard'),
                          ),
                          const Spacer(),
                          OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Colors.white70,
                              side: const BorderSide(color: Colors.white24),
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                            ),
                            onPressed: () => Navigator.of(ctx).pop(),
                            child: const Text('Review Table'),
                          ),
                          const SizedBox(width: 8),
                          ElevatedButton.icon(
                            icon: const Icon(Icons.play_arrow_rounded, size: 16),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFFD4AF37),
                              foregroundColor: const Color(0xFF241A00),
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                            ),
                            onPressed: () {
                              Navigator.of(ctx).pop();
                              _checkTournamentStatus(context, ref);
                            },
                            label: Text(
                              'Next Deal',
                              style: GoogleFonts.outfit(fontWeight: FontWeight.w800),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      );
    }

    if (optimalDeadwood < currentDeadwood) {
      showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: const Color(0xFF141E18),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: const BorderSide(color: AppColors.accent, width: 1.5),
          ),
          title: const Row(
            children: [
              Icon(Icons.auto_awesome, color: AppColors.accent, size: 24),
              SizedBox(width: 8),
              Text('Lower Score Available!',
                  style: TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 18,
                      fontWeight: FontWeight.bold)),
            ],
          ),
          content: Text(
            'Your current arrangement has $currentDeadwood PTS.\n\n'
            'Auto-Arrange can reorganize your sequences and jokers to achieve $optimalDeadwood PTS (saves ${currentDeadwood - optimalDeadwood} pts)!',
            style: const TextStyle(
                color: AppColors.textSecondary, fontSize: 14, height: 1.4),
          ),
          actions: [
            TextButton(
              onPressed: () {
                Navigator.of(ctx).pop();

                executeSubmit();
              },
              child: Text(
                'Keep $currentDeadwood PTS',
                style: const TextStyle(color: AppColors.textMuted),
              ),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.accent,
                foregroundColor: Colors.black,
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8)),
              ),
              onPressed: () {
                Navigator.of(ctx).pop();

                notifier.autoGroupHand();

                executeSubmit();
              },
              child: Text(
                'Auto-Arrange to $optimalDeadwood PTS & Submit',
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
          ],
        ),
      );
    } else {
      executeSubmit();
    }
  }

  void _handleDrop(BuildContext context, WidgetRef ref) {
    final notifier = ref.read(gameTableProvider.notifier);
    if (!notifier.canHumanDrop) return;
    // Freeze the clock now, not a frame later, so a timeout can't auto-draw
    // while the confirmation is on screen.
    notifier.setTurnTimerPaused(true);

    final tableState = ref.read(gameTableProvider);

    final isFirstDrop =
        ref.read(gameTableProvider.notifier).isHumanFirstDrop;

    final penalty = isFirstDrop
        ? tableState.gameSettings.firstDropPenalty
        : tableState.gameSettings.middleDropPenalty;

    showDialog(
      context: context,
      builder: (ctx) {
        return AlertDialog(
          backgroundColor: const Color(0xFF141E18),
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Text('Drop Current Hand?',
              style: TextStyle(color: AppColors.textPrimary)),
          content: Text(
            'You will drop this hand and receive $penalty penalty points (${isFirstDrop ? "First Drop" : "Middle Drop"}).',
            style: const TextStyle(color: AppColors.textSecondary),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Cancel',
                  style: TextStyle(color: AppColors.textMuted)),
            ),
            ElevatedButton(
              style:
                  ElevatedButton.styleFrom(backgroundColor: AppColors.danger),
              onPressed: () {
                Navigator.of(ctx).pop();
                // Only move on if the drop really happened.
                if (notifier.dropCurrentHand()) {
                  _checkTournamentStatus(context, ref);
                }
              },
              child: const Text('Confirm Drop',
                  style: TextStyle(color: Colors.white)),
            ),
          ],
        );
      },
    );
  }

  void _checkTournamentStatus(BuildContext context, WidgetRef ref) {
    final tableState = ref.read(gameTableProvider);

    final notifier = ref.read(gameTableProvider.notifier);

    if (tableState.isTournamentOver) {
      // The only in-game interstitial slot: once the whole match is over
      // (never between deals). Cooldown and failures are handled inside.
      unawaited(AdsService.instance.maybeShowInterstitial());
      final isHumanWinner = tableState.isHumanTournamentWinner;
      String contentMessage = '';
      if (tableState.gameSettings.isPointsRummy) {
        contentMessage = isHumanWinner
            ? 'Congratulations! You won the Points Rummy match with ${tableState.totalHumanScore} points (Maya: ${tableState.totalAiScore} pts)!'
            : 'Maya Bot won the Points Rummy match with ${tableState.totalAiScore} points (You: ${tableState.totalHumanScore} pts).';
      } else if (tableState.gameSettings.isDealsRummy) {
        contentMessage = isHumanWinner
            ? 'Congratulations! You won the Best of 2 Deals match! Final: You: ${tableState.totalHumanScore} pts • Maya: ${tableState.totalAiScore} pts.'
            : 'Maya Bot won the Best of 2 Deals match. Final: Maya: ${tableState.totalAiScore} pts • You: ${tableState.totalHumanScore} pts.';
      } else {
        contentMessage = isHumanWinner
            ? 'Congratulations! Maya Bot reached ${tableState.totalAiScore} points and is eliminated! You won the tournament with ${tableState.totalHumanScore} points!'
            : 'You reached ${tableState.totalHumanScore} points (limit ${tableState.gameSettings.eliminationScore}) and have been eliminated.';
      }

      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (ctx) {
          return AlertDialog(
            backgroundColor: const Color(0xFF141E18),
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            title: Text(
              isHumanWinner ? '🏆 VICTORY!' : '💀 MATCH OVER',
              style: TextStyle(
                color: isHumanWinner ? AppColors.success : AppColors.danger,
                fontWeight: FontWeight.bold,
              ),
            ),
            content: Text(
              contentMessage,
              style: const TextStyle(color: AppColors.textPrimary),
            ),
            actions: [
              TextButton(
                onPressed: () {
                  Navigator.of(ctx).pop();

                  _openScoreCard(context, ref);
                },
                child: const Text('View Scorecard',
                    style: TextStyle(color: AppColors.accent)),
              ),
              OutlinedButton(
                style: OutlinedButton.styleFrom(
                  foregroundColor: Colors.white70,
                  side: const BorderSide(color: Colors.white24),
                ),
                onPressed: () {
                  Navigator.of(ctx).pop();

                  // Close to review final table state
                },
                child: const Text('Review Table'),
              ),
              ElevatedButton(
                style:
                    ElevatedButton.styleFrom(backgroundColor: AppColors.accent),
                onPressed: () {
                  Navigator.of(ctx).pop();

                  notifier.resetTournament();
                },
                child: const Text('New Tournament',
                    style: TextStyle(
                        color: Colors.black, fontWeight: FontWeight.bold)),
              ),
            ],
          );
        },
      );
    } else {
      notifier.startNextRound();
    }
  }
}

class _DashedBorderPainter extends CustomPainter {
  final Color color;

  final double strokeWidth;

  final double dash;

  final double gap;

  final double radius;

  const _DashedBorderPainter({
    required this.color,
    this.strokeWidth = 1.5,
    this.dash = 6.0,
    this.gap = 4.0,
    this.radius = 12.0,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke;

    final path = Path()
      ..addRRect(RRect.fromRectAndRadius(
        Rect.fromLTWH(0, 0, size.width, size.height),
        Radius.circular(radius),
      ));

    final dashPath = Path();

    for (final metric in path.computeMetrics()) {
      double distance = 0.0;

      while (distance < metric.length) {
        final length =
            (distance + dash > metric.length) ? metric.length - distance : dash;

        dashPath.addPath(
            metric.extractPath(distance, distance + length), Offset.zero);

        distance += dash + gap;
      }
    }

    canvas.drawPath(dashPath, paint);
  }

  @override
  bool shouldRepaint(covariant _DashedBorderPainter oldDelegate) =>
      color != oldDelegate.color || strokeWidth != oldDelegate.strokeWidth;
}
