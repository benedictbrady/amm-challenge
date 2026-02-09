// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AMMStrategyBase} from "./AMMStrategyBase.sol";
import {TradeInfo} from "./IAMMStrategy.sol";

/// @title Adversarial Selection Defender
/// @notice Widens fees preemptively on the side likely to face arbitrage
contract Strategy is AMMStrategyBase {
    // slots[0] = bidFee (WAD)
    // slots[1] = askFee (WAD)  
    // slots[2] = lastSpot (WAD) - previous spot price
    // slots[3] = spotEma (WAD) - EMA of spot for trend detection
    // slots[4] = volEma (WAD) - EMA of |Δspot|/spot
    // slots[5] = recentArbCount - counter for consecutive likely arbs
    // slots[6] = lastSide - 0=sell, 1=buy

    uint256 private constant BASE_FEE_BPS = 26;  // Start below normalizer
    uint256 private constant TIGHT_FEE_BPS = 22; // When calm
    uint256 private constant WIDE_FEE_BPS = 55;  // When vulnerable
    uint256 private constant SAFE_FEE_BPS = 23;  // Non-vulnerable side
    
    uint256 private constant ALPHA_VOL = 95e16;  // 0.95 for volatility EMA
    uint256 private constant ALPHA_SPOT = 98e16; // 0.98 for spot EMA

    function afterInitialize(uint256 initialX, uint256 initialY)
        external
        override
        returns (uint256, uint256)
    {
        uint256 initSpot = wdiv(initialY, initialX);
        uint256 baseFee = bpsToWad(BASE_FEE_BPS);
        
        slots[0] = baseFee;  // bidFee
        slots[1] = baseFee;  // askFee
        slots[2] = initSpot; // lastSpot
        slots[3] = initSpot; // spotEma
        slots[4] = 0;        // volEma
        slots[5] = 0;        // recentArbCount
        slots[6] = 0;        // lastSide
        
        return (baseFee, baseFee);
    }

    function afterSwap(TradeInfo calldata trade)
        external
        override
        returns (uint256 bidFee, uint256 askFee)
    {
        // Current spot price (post-trade)
        uint256 spot = wdiv(trade.reserveY, trade.reserveX);
        uint256 lastSpot = slots[2];
        
        if (lastSpot == 0) lastSpot = spot;

        // === 1. Detect spot price move ===
        uint256 spotChange = absDiff(spot, lastSpot);
        uint256 relMove = lastSpot > 0 ? wdiv(spotChange, lastSpot) : 0;
        
        // Update volatility EMA
        uint256 vol = slots[4];
        if (vol == 0) {
            vol = relMove;
        } else {
            vol = wmul(vol, ALPHA_VOL) + wmul(relMove, WAD - ALPHA_VOL);
        }
        slots[4] = vol;
        
        // Update spot EMA (for trend)
        uint256 spotEma = slots[3];
        if (spotEma == 0) {
            spotEma = spot;
        } else {
            spotEma = wmul(spotEma, ALPHA_SPOT) + wmul(spot, WAD - ALPHA_SPOT);
        }
        slots[3] = spotEma;

        // === 2. Detect if this trade was likely an arb ===
        // Arbs are characterized by:
        // - Moderate to large size relative to reserves
        // - Cause spot to move toward "fair" (which we approximate via trend)
        
        uint256 tradeSize = wdiv(trade.amountY, trade.reserveY);
        bool moderateSize = tradeSize > WAD / 200;  // > 0.5%
        bool bigMove = relMove > WAD / 2000;        // > 0.05%
        
        bool likelyArb = (moderateSize && bigMove);
        
        uint256 arbCount = slots[5];
        if (likelyArb) {
            arbCount = (arbCount + 1) < 5 ? arbCount + 1 : 5; // cap at 5
        } else {
            arbCount = arbCount > 0 ? arbCount - 1 : 0;
        }
        slots[5] = arbCount;

        // === 3. Determine which side is vulnerable ===
        // If spot just INCREASED: we now overprice X → vulnerable to traders SELLING X to us (we BUY) → widen BID
        // If spot just DECREASED: we now underprice X → vulnerable to traders BUYING X from us (we SELL) → widen ASK
        
        bool spotRising = spot > lastSpot;
        bool spotFalling = spot < lastSpot;
        
        // High-volatility regime detection
        bool highVol = vol > WAD / 1000; // > 0.1%
        bool veryHighVol = vol > WAD / 500; // > 0.2%
        
        // === 4. Set asymmetric fees ===
        uint256 tightFee = bpsToWad(TIGHT_FEE_BPS);
        uint256 safeFee = bpsToWad(SAFE_FEE_BPS);
        uint256 wideFee = bpsToWad(WIDE_FEE_BPS);
        uint256 baseFee = bpsToWad(BASE_FEE_BPS);
        
        if (veryHighVol || arbCount >= 3) {
            // Very noisy - widen both sides temporarily
            bidFee = baseFee + bpsToWad(15);
            askFee = baseFee + bpsToWad(15);
        } else if (highVol) {
            // Elevated vol - be defensive on vulnerable side
            if (spotRising && bigMove) {
                // Just moved up → vulnerable to sells → widen bid
                bidFee = wideFee;
                askFee = safeFee;
            } else if (spotFalling && bigMove) {
                // Just moved down → vulnerable to buys → widen ask
                bidFee = safeFee;
                askFee = wideFee;
            } else {
                // Unclear direction - stay at base
                bidFee = baseFee;
                askFee = baseFee;
            }
        } else {
            // Low vol - be competitive
            if (spotRising && moderateSize) {
                bidFee = baseFee + bpsToWad(8);
                askFee = tightFee;
            } else if (spotFalling && moderateSize) {
                bidFee = tightFee;
                askFee = baseFee + bpsToWad(8);
            } else {
                // Calm market - go aggressive
                bidFee = tightFee;
                askFee = tightFee;
            }
        }

        // === 5. Apply bounds and clamp ===
        uint256 minFee = bpsToWad(18);  // Never go below 18 bps
        uint256 maxFee = bpsToWad(70);  // Never above 70 bps
        
        if (bidFee < minFee) bidFee = minFee;
        if (askFee < minFee) askFee = minFee;
        if (bidFee > maxFee) bidFee = maxFee;
        if (askFee > maxFee) askFee = maxFee;
        
        bidFee = clampFee(bidFee);
        askFee = clampFee(askFee);

        // === 6. Persist state ===
        slots[0] = bidFee;
        slots[1] = askFee;
        slots[2] = spot;
        slots[6] = trade.isBuy ? 1 : 0;
        
        return (bidFee, askFee);
    }

    function getName() external pure override returns (string memory) {
        return "AdversarialDefender_v2";
    }
}
