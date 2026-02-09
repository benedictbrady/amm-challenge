// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AMMStrategyBase} from "./AMMStrategyBase.sol";
import {TradeInfo} from "./IAMMStrategy.sol";

/// @title Adaptive Market Maker Strategy
/// @notice Dynamically adjusts fees based on trade flow, volatility, and order imbalance
contract Strategy is AMMStrategyBase {
    // Storage layout:
    // slots[0] = current symmetric fee (WAD)
    // slots[1] = bid fee adjustment (WAD) - added to base for buys
    // slots[2] = ask fee adjustment (WAD) - added to base for sells  
    // slots[3] = last spot price estimate (reserveY/reserveX in WAD)
    // slots[4] = volatility EMA (squared returns, scaled)
    // slots[5] = order flow imbalance (buys - sells, with 1e18 offset for signedness)
    // slots[6] = last trade size (Y terms, WAD)
    // slots[7] = consecutive same-direction count
    // slots[8] = last direction (0 = sell, 1 = buy)

    uint256 constant IMBALANCE_OFFSET = 1e36; // Large offset to handle negative imbalance
    uint256 constant VOL_DECAY = 95e16;       // 0.95 - EMA decay for volatility
    uint256 constant VOL_FACTOR = 5e16;       // 0.05 - new data weight
    uint256 constant IMBALANCE_DECAY = 98e16; // 0.98 - slow decay for flow imbalance
    
    // Fee parameters (in bps, converted to WAD at use)
    uint256 constant BASE_FEE_BPS = 28;       // Slightly undercut normalizer
    uint256 constant MIN_FEE_BPS = 15;        // Aggressive minimum
    uint256 constant MAX_FEE_BPS = 80;        // Don't go too wide
    uint256 constant SPIKE_FEE_BPS = 25;      // Fee spike after large trade
    uint256 constant DECAY_BPS = 2;           // Fee decay per step
    uint256 constant IMBALANCE_FACTOR_BPS = 5; // Fee adjustment per imbalance unit

    function afterInitialize(uint256 initialX, uint256 initialY) 
        external override returns (uint256, uint256) 
    {
        uint256 baseFee = bpsToWad(BASE_FEE_BPS);
        slots[0] = baseFee;
        slots[1] = 0; // No bid adjustment
        slots[2] = 0; // No ask adjustment
        slots[3] = wdiv(initialY, initialX); // Initial price
        slots[4] = bpsToWad(1); // Initial vol estimate (1 bps squared, small)
        slots[5] = IMBALANCE_OFFSET; // Neutral imbalance
        slots[6] = 0;
        slots[7] = 0;
        slots[8] = 0;
        
        return (baseFee, baseFee);
    }

    function afterSwap(TradeInfo calldata trade) 
        external override returns (uint256 bidFee, uint256 askFee) 
    {
        // === 1. Update volatility estimate ===
        uint256 lastPrice = slots[3];
        uint256 currentPrice = wdiv(trade.reserveY, trade.reserveX);
        
        uint256 priceChange;
        if (currentPrice > lastPrice) {
            priceChange = wdiv(currentPrice - lastPrice, lastPrice);
        } else {
            priceChange = wdiv(lastPrice - currentPrice, lastPrice);
        }
        
        // Squared return (volatility proxy)
        uint256 sqReturn = wmul(priceChange, priceChange);
        uint256 volEma = slots[4];
        volEma = wmul(volEma, VOL_DECAY) + wmul(sqReturn, VOL_FACTOR);
        
        slots[3] = currentPrice;
        slots[4] = volEma;

        // === 2. Detect trade type (arb vs retail) ===
        // Large trades relative to reserves are likely arbs
        uint256 tradeRatio = wdiv(trade.amountY, trade.reserveY + trade.amountY);
        bool isLargeTrade = tradeRatio > WAD / 50;  // > 2% of reserves
        bool isVeryLargeTrade = tradeRatio > WAD / 20; // > 5% of reserves

        // === 3. Update order flow imbalance ===
        uint256 imbalance = slots[5];
        // Decay existing imbalance
        if (imbalance > IMBALANCE_OFFSET) {
            uint256 posImb = imbalance - IMBALANCE_OFFSET;
            posImb = wmul(posImb, IMBALANCE_DECAY);
            imbalance = IMBALANCE_OFFSET + posImb;
        } else {
            uint256 negImb = IMBALANCE_OFFSET - imbalance;
            negImb = wmul(negImb, IMBALANCE_DECAY);
            imbalance = IMBALANCE_OFFSET - negImb;
        }
        
        // Add current trade's contribution (scaled by size)
        uint256 sizeContrib = trade.amountY / 1e16; // Scale down
        if (trade.isBuy) {
            imbalance = imbalance + sizeContrib;
        } else {
            if (imbalance > sizeContrib) {
                imbalance = imbalance - sizeContrib;
            } else {
                imbalance = 0;
            }
        }
        slots[5] = imbalance;

        // === 4. Track consecutive direction ===
        uint256 lastDir = slots[8];
        uint256 consecutive = slots[7];
        uint256 currentDir = trade.isBuy ? 1 : 0;
        
        if (currentDir == lastDir) {
            consecutive = consecutive + 1;
            if (consecutive > 10) consecutive = 10; // Cap
        } else {
            consecutive = 1;
        }
        slots[7] = consecutive;
        slots[8] = currentDir;

        // === 5. Calculate base fee from volatility ===
        // Higher vol → higher base fee
        // sqrt(volEma) gives us vol in same units as price
        uint256 volSqrt = sqrt(volEma * WAD); // sqrt in WAD
        
        // Scale vol to fee adjustment: ~1% vol → ~5bps extra
        uint256 volAdjust = volSqrt * 500 / WAD; // bps adjustment
        if (volAdjust > 30) volAdjust = 30; // Cap vol adjustment
        
        uint256 baseFee = slots[0];
        uint256 targetBase = bpsToWad(BASE_FEE_BPS + volAdjust);

        // === 6. Handle large trade spike ===
        if (isVeryLargeTrade) {
            // Big spike for very large trades
            baseFee = clampFee(targetBase + bpsToWad(SPIKE_FEE_BPS));
        } else if (isLargeTrade) {
            // Moderate spike
            baseFee = clampFee(targetBase + bpsToWad(SPIKE_FEE_BPS / 2));
        } else {
            // Decay toward target
            if (baseFee > targetBase + bpsToWad(DECAY_BPS)) {
                baseFee = baseFee - bpsToWad(DECAY_BPS);
            } else if (baseFee < targetBase) {
                baseFee = targetBase;
            }
        }
        
        // Enforce bounds
        uint256 minFee = bpsToWad(MIN_FEE_BPS);
        uint256 maxFee = bpsToWad(MAX_FEE_BPS);
        if (baseFee < minFee) baseFee = minFee;
        if (baseFee > maxFee) baseFee = maxFee;
        
        slots[0] = baseFee;

        // === 7. Calculate asymmetric adjustment ===
        // If imbalance is positive (more buys), ask side is "hot" → widen ask
        // If imbalance is negative (more sells), bid side is "hot" → widen bid
        uint256 bidAdj = 0;
        uint256 askAdj = 0;
        
        if (imbalance > IMBALANCE_OFFSET) {
            // More buys than sells - sellers (ask side) facing informed flow
            uint256 imbMag = (imbalance - IMBALANCE_OFFSET) / 1e14;
            askAdj = bpsToWad(imbMag * IMBALANCE_FACTOR_BPS / 100);
            if (askAdj > bpsToWad(15)) askAdj = bpsToWad(15);
        } else {
            // More sells than buys - buyers (bid side) facing informed flow  
            uint256 imbMag = (IMBALANCE_OFFSET - imbalance) / 1e14;
            bidAdj = bpsToWad(imbMag * IMBALANCE_FACTOR_BPS / 100);
            if (bidAdj > bpsToWad(15)) bidAdj = bpsToWad(15);
        }

        // === 8. Extra penalty for consecutive same-direction trades ===
        if (consecutive >= 3) {
            uint256 consAdj = bpsToWad((consecutive - 2) * 3);
            if (consAdj > bpsToWad(15)) consAdj = bpsToWad(15);
            if (trade.isBuy) {
                askAdj = askAdj + consAdj;
            } else {
                bidAdj = bidAdj + consAdj;
            }
        }

        slots[1] = bidAdj;
        slots[2] = askAdj;

        // === 9. Final fees ===
        bidFee = clampFee(baseFee + bidAdj);
        askFee = clampFee(baseFee + askAdj);
        
        return (bidFee, askFee);
    }

    function getName() external pure override returns (string memory) {
        return "AdaptiveMMv1";
    }
}
