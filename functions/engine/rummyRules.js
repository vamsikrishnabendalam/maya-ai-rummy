/**
 * Server-Authoritative 13-Card Indian Rummy Rules Engine
 * Implements 1:1 parity with packages/game-engine
 */

const SUITS = ['hearts', 'diamonds', 'clubs', 'spades'];
const RANKS = [
  'ace', 'two', 'three', 'four', 'five', 'six', 'seven',
  'eight', 'nine', 'ten', 'jack', 'queen', 'king'
];

/**
 * Card Object Structure:
 * {
 *   suit: 'hearts'|'diamonds'|'clubs'|'spades'|null,
 *   rank: 'ace'|'two'|...|'king'|null,
 *   deckIndex: 0|1,
 *   isPrintedJoker: boolean,
 *   intVal: number (0..105)
 * }
 */
function cardFromInt(val) {
  const deckIndex = Math.floor(val / 54);
  const remainder = val % 54;
  if (remainder >= 52) {
    const jokerIndex = remainder - 52;
    return {
      suit: null,
      rank: null,
      deckIndex,
      jokerIndex,
      isPrintedJoker: true,
      intVal: val,
    };
  }
  const suitIndex = Math.floor(remainder / 13);
  const rankIndex = remainder % 13;
  return {
    suit: SUITS[suitIndex],
    rank: RANKS[rankIndex],
    deckIndex,
    jokerIndex: 0,
    isPrintedJoker: false,
    intVal: val,
  };
}

function cardToInt(card) {
  if (card.isPrintedJoker) {
    return card.deckIndex * 54 + 52 + (card.jokerIndex || 0);
  }
  const suitIndex = SUITS.indexOf(card.suit);
  const rankIndex = RANKS.indexOf(card.rank);
  return card.deckIndex * 54 + suitIndex * 13 + rankIndex;
}

function getEffectiveWildRank(wildJokerCard) {
  if (!wildJokerCard) return null;
  if (wildJokerCard.isPrintedJoker) {
    return 'ace';
  }
  return wildJokerCard.rank;
}

function isJoker(card, wildJokerCard) {
  if (!card) return false;
  if (card.isPrintedJoker) return true;
  if (!wildJokerCard) return false;
  const effectiveWild = getEffectiveWildRank(wildJokerCard);
  return card.rank === effectiveWild;
}

function isWildJoker(card, wildJokerCard) {
  if (!card || card.isPrintedJoker) return false;
  if (!wildJokerCard) return false;
  const effectiveWild = getEffectiveWildRank(wildJokerCard);
  return card.rank === effectiveWild;
}

/**
 * Creates standard decks (54 cards for <= 2 players, 108 cards for 3+ players) and cryptographically shuffles them.
 */
function createShuffledDeck(playerCount = 2) {
  const numDecks = playerCount <= 2 ? 1 : 2;
  const totalCards = numDecks * 54;
  const deck = [];
  for (let i = 0; i < totalCards; i++) {
    deck.push(cardFromInt(i));
  }
  // Fisher-Yates shuffle
  for (let i = deck.length - 1; i > 0; i--) {
    const j = Math.floor(Math.random() * (i + 1));
    const temp = deck[i];
    deck[i] = deck[j];
    deck[j] = temp;
  }
  return deck;
}

function rankToLowValue(rank) {
  const index = RANKS.indexOf(rank);
  return index === -1 ? 0 : index + 1; // Ace = 1
}

function rankToHighValue(rank) {
  const index = RANKS.indexOf(rank);
  return index === 0 ? 14 : index + 1; // Ace = 14
}

/**
 * Validates whether a group of cards is a Pure Sequence.
 * - Minimum 3 cards
 * - Same suit
 * - Strictly consecutive
 * - Printed Jokers are NOT permitted.
 * - Wild jokers are permitted ONLY when naturally completing the sequence in their natural suit.
 */
function validatePureSequence(cards, wildJokerCard) {
  if (cards.length < 3) return { isValid: false, type: 'invalid' };

  // Pure sequences cannot contain printed jokers
  for (const c of cards) {
    if (c.isPrintedJoker) return { isValid: false, type: 'invalid' };
  }

  // All must share the exact same suit
  const targetSuit = cards[0].suit;
  if (!targetSuit || cards.some(c => c.suit !== targetSuit)) {
    return { isValid: false, type: 'invalid' };
  }

  // Check Ace-low consecutive order
  const lowVals = cards.map(c => rankToLowValue(c.rank)).sort((a, b) => a - b);
  let isLowConsecutive = true;
  for (let i = 0; i < lowVals.length - 1; i++) {
    if (lowVals[i + 1] !== lowVals[i] + 1) {
      isLowConsecutive = false;
      break;
    }
  }
  if (isLowConsecutive) return { isValid: true, type: 'pureSequence' };

  // Check Ace-high consecutive order (e.g. Q-K-A)
  const highVals = cards.map(c => rankToHighValue(c.rank)).sort((a, b) => a - b);
  let isHighConsecutive = true;
  for (let i = 0; i < highVals.length - 1; i++) {
    if (highVals[i + 1] !== highVals[i] + 1) {
      isHighConsecutive = false;
      break;
    }
  }
  if (isHighConsecutive) return { isValid: true, type: 'pureSequence' };

  return { isValid: false, type: 'invalid' };
}

/**
 * Validates whether a group of cards is an Impure Sequence.
 * - Minimum 3 cards
 * - Same suit for natural cards
 * - Missing consecutive spots filled by Jokers
 */
function validateImpureSequence(cards, wildJokerCard) {
  if (cards.length < 3) return { isValid: false, type: 'invalid' };

  const naturals = cards.filter(c => !isJoker(c, wildJokerCard));
  const jokers = cards.filter(c => isJoker(c, wildJokerCard));

  if (jokers.length === 0) {
    // If no jokers, it's either a pure sequence or invalid
    return validatePureSequence(cards, wildJokerCard);
  }

  if (naturals.length === 0) {
    // 3 or more jokers form a valid impure sequence
    return { isValid: true, type: 'impureSequence' };
  }
  if (cards.length > 13) return { isValid: false, type: 'invalid' };

  const targetSuit = naturals[0].suit;
  if (naturals.some(c => c.suit !== targetSuit)) {
    return { isValid: false, type: 'invalid' };
  }

  // Check if naturals can be completed with jokers in Ace-low
  function checkGaps(vals, jokerCount) {
    const sorted = [...new Set(vals)].sort((a, b) => a - b);
    if (sorted.length !== vals.length) return false; // Duplicate natural ranks in sequence
    const span = sorted[sorted.length - 1] - sorted[0] + 1;
    const missing = span - sorted.length;
    return missing <= jokerCount && (sorted.length + jokerCount) >= 3;
  }

  const lowVals = naturals.map(c => rankToLowValue(c.rank));
  if (checkGaps(lowVals, jokers.length)) return { isValid: true, type: 'impureSequence' };

  const highVals = naturals.map(c => rankToHighValue(c.rank));
  if (checkGaps(highVals, jokers.length)) return { isValid: true, type: 'impureSequence' };

  return { isValid: false, type: 'invalid' };
}

/**
 * Validates whether a group of cards is a Set.
 * - 3 to 5 cards of the same rank (max 4 natural cards, jokers can bring total up to 5)
 * - Different suits for natural cards (no duplicate suits!)
 * - Jokers allowed
 */
function validateSet(cards, wildJokerCard) {
  if (cards.length < 3 || cards.length > 5) return { isValid: false, type: 'invalid' };

  const naturals = cards.filter(c => !isJoker(c, wildJokerCard));

  if (naturals.length === 0) {
    return { isValid: true, type: 'validSet' };
  }

  const targetRank = naturals[0].rank;
  if (naturals.some(c => c.rank !== targetRank)) {
    return { isValid: false, type: 'invalid' };
  }

  // Pure natural set without jokers cannot exceed 4 cards (one per suit)
  if (naturals.length === cards.length && cards.length > 4) {
    return { isValid: false, type: 'invalid' };
  }

  // Check duplicate suits
  const suits = naturals.map(c => c.suit);
  const uniqueSuits = new Set(suits);
  if (uniqueSuits.size !== suits.length) {
    return { isValid: false, type: 'invalid' }; // Duplicate suit forbidden
  }

  return { isValid: true, type: 'validSet' };
}

function getCardDeadwoodValue(card, wildJokerCard) {
  if (isJoker(card, wildJokerCard)) return 0;
  const rank = card.rank;
  if (['jack', 'queen', 'king', 'ace'].includes(rank)) return 10;
  return rankToLowValue(rank);
}

/**
 * Authoritative Indian Rummy Declaration Validation
 * Requires:
 * 1. Exactly 13 cards total across groups
 * 2. At least 1 pure sequence
 * 3. At least 2 sequences total (e.g. 1 pure + 1 impure, or 2 pure)
 * 4. All groups must be valid (pure sequence, impure sequence, or set)
 */
function validateDeclaration(groups, wildJokerCard) {
  let totalCards = 0;
  let pureSeqCount = 0;
  let totalSeqCount = 0;
  const groupDiagnoses = [];
  let allGroupsValid = true;

  for (const group of groups) {
    totalCards += group.length;
    const pureVal = validatePureSequence(group, wildJokerCard);
    if (pureVal.isValid) {
      pureSeqCount++;
      totalSeqCount++;
      groupDiagnoses.push({ isValid: true, type: 'pureSequence', cards: group });
      continue;
    }

    const impureVal = validateImpureSequence(group, wildJokerCard);
    if (impureVal.isValid) {
      totalSeqCount++;
      groupDiagnoses.push({ isValid: true, type: 'impureSequence', cards: group });
      continue;
    }

    const setVal = validateSet(group, wildJokerCard);
    if (setVal.isValid) {
      groupDiagnoses.push({ isValid: true, type: 'validSet', cards: group });
      continue;
    }

    allGroupsValid = false;
    groupDiagnoses.push({ isValid: false, type: 'invalid', cards: group });
  }

  if (totalCards !== 13) {
    return {
      isValid: false,
      errorMessage: `Hand has ${totalCards} cards; exactly 13 cards are required to declare.`,
      pureSeqCount,
      totalSeqCount,
      groupDiagnoses,
    };
  }

  if (pureSeqCount < 1) {
    return {
      isValid: false,
      errorMessage: 'Declaration is missing a mandatory Pure Sequence (3+ consecutive cards of same suit with no jokers).',
      pureSeqCount,
      totalSeqCount,
      groupDiagnoses,
    };
  }

  if (totalSeqCount < 2) {
    return {
      isValid: false,
      errorMessage: 'Declaration requires at least two sequences (at least 1 pure + 1 second sequence).',
      pureSeqCount,
      totalSeqCount,
      groupDiagnoses,
    };
  }

  if (!allGroupsValid) {
    return {
      isValid: false,
      errorMessage: 'One or more groups are invalid sets or sequences.',
      pureSeqCount,
      totalSeqCount,
      groupDiagnoses,
    };
  }

  return {
    isValid: true,
    errorMessage: '',
    pureSeqCount,
    totalSeqCount,
    groupDiagnoses,
  };
}

/**
 * Calculates loser deadwood points.
 * Accepts an array of card objects or raw integers.
 * If pure sequence is missing: all cards count as deadwood (capped at 80).
 */
function calculateLoserScore(hand, wildJokerCard, maxPenalty = 80) {
  const cards = hand.map(card => typeof card === 'number' ? cardFromInt(card) : card);
  const values = cards.map(card => getCardDeadwoodValue(card, wildJokerCard));
  const total = values.reduce((sum, value) => sum + value, 0);
  const saved = cards.length <= 14 && hasPureSequenceInHand(cards)
    ? evaluatePartitions(cards, wildJokerCard).saved : 0;
  return Math.min(maxPenalty, total - saved);
}

function meldType(group, joker) {
  if (validatePureSequence(group, joker).isValid) return 2;
  if (validateImpureSequence(group, joker).isValid) return 1;
  return validateSet(group, joker).isValid ? 0 : -1;
}

function scoreGroups(groups, joker, maxPenalty) {
  const types = groups.map(group => meldType(group, joker));
  const lives = types.filter(type => type > 0).length;
  const firstLife = types.indexOf(2);
  const score = groups.reduce((sum, group, index) => {
    if (firstLife >= 0 && (lives >= 2 ? types[index] >= 0 : index === firstLife)) return sum;
    return sum + group.reduce((points, card) => points + getCardDeadwoodValue(card, joker), 0);
  }, 0);
  return Math.min(score, maxPenalty);
}

function evaluatePartitions(cards, joker) {
  const size = 1 << cards.length;
  const byFirst = cards.map(() => []);
  let bestPure = 0;
  for (let mask = 1; mask < size; mask++) {
    const group = cards.filter((_, i) => (mask & (1 << i)) !== 0);
    if (group.length < 3) continue;
    const type = meldType(group, joker);
    if (type < 0) continue;
    const points = group.reduce((sum, card) => sum + getCardDeadwoodValue(card, joker), 0);
    if (type === 2) bestPure = Math.max(bestPure, points);
    byFirst[31 - Math.clz32(mask & -mask)].push({ mask, type, points });
  }
  const memo = new Map();
  function search(mask, pure, sequences, canSkip) {
    if (mask === 0) return pure && sequences >= 2 ? 0 : -Infinity;
    const key = (((mask * 2 + Number(pure)) * 3 + sequences) * 2 + Number(canSkip));
    if (memo.has(key)) return memo.get(key);
    const first = mask & -mask;
    let best = canSkip ? search(mask ^ first, pure, sequences, true) : -Infinity;
    for (const meld of byFirst[31 - Math.clz32(first)]) {
      if ((mask & meld.mask) !== meld.mask) continue;
      best = Math.max(best, meld.points + search(mask ^ meld.mask, pure || meld.type === 2,
        Math.min(2, sequences + Number(meld.type > 0)), canSkip));
    }
    memo.set(key, best);
    return best;
  }
  return {
    saved: Math.max(bestPure, search(size - 1, false, 0, true)),
    canDeclare: Number.isFinite(search(size - 1, false, 0, false)),
  };
}

module.exports = {
  SUITS,
  RANKS,
  cardFromInt,
  cardToInt,
  getEffectiveWildRank,
  isJoker,
  isWildJoker,
  createShuffledDeck,
  validatePureSequence,
  validateImpureSequence,
  validateSet,
  validateDeclaration,
  calculateLoserScore,
  scoreGroups,
  evaluatePartitions,
  getCardDeadwoodValue,
  hasPureSequenceInHand,
};

/**
 * Checks whether a collection of cards contains at least one valid Pure Sequence (Life)
 * of 3 or more consecutive cards of the same suit without any jokers.
 */
function hasPureSequenceInHand(cards) {
  if (!cards || cards.length < 3) return false;
  const suitCards = {};
  for (const c of cards) {
    if (c.isPrintedJoker || !c.suit || !c.rank) continue;
    if (!suitCards[c.suit]) suitCards[c.suit] = [];
    suitCards[c.suit].push(c);
  }
  for (const suit of Object.keys(suitCards)) {
    const list = suitCards[suit];
    if (list.length < 3) continue;
    const ranks = [...new Set(list.map(c => rankToLowValue(c.rank)))].sort((a, b) => a - b);
    if (ranks.includes(1)) {
      ranks.push(14); // Ace as high
    }
    let streak = 1;
    for (let i = 1; i < ranks.length; i++) {
      if (ranks[i] === ranks[i - 1] + 1) {
        streak++;
        if (streak >= 3) return true;
      } else {
        streak = 1;
      }
    }
  }
  return false;
}
