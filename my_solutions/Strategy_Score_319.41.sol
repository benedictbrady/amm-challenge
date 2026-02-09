// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AMMStrategyBase} from "./AMMStrategyBase.sol";
import {IAMMStrategy, TradeInfo} from "./IAMMStrategy.sol";

/// @title Starter Strategy - 50 Basis Points
/// @notice A starting point with fixed 50 bps fees. Copy and modify this file.
contract Strategy is AMMStrategyBase {

    uint256 public constant FEE = 50 * BPS;

    /// @inheritdoc IAMMStrategy
    function afterInitialize(
        uint256 initialX,
        uint256 initialY
    ) external override returns (uint256, uint256) {
        // Compute initial spot price and start near normalizer
        uint256 price = initialX == 0 ? WAD : wdiv(initialY, initialX);
        uint256 midFee = bpsToWad(30);

        // Symmetric bid/ask to start
        uint256 bidFee = midFee;
        uint256 askFee = midFee;

        // Persist initial state
        slots[0] = bidFee;   // bid fee
        slots[1] = askFee;   // ask fee
        slots[2] = price;    // last price
        slots[3] = 0;        // volatility EMA
        slots[4] = 0;        // intensity EMA

        return (bidFee, askFee);
    }

    /// @inheritdoc IAMMStrategy
    function afterSwap(
        TradeInfo calldata trade
    ) external override returns (uint256, uint256) {
        // State layout:
        // slots[0] = current bid fee (WAD)
        // slots[1] = current ask fee (WAD)
        // slots[2] = last spot price (WAD)
        // slots[3] = EMA of relative price move (volatility proxy, WAD)
        // slots[4] = EMA of trade size as fraction of reserves (intensity, WAD)

        uint256 prevBid = slots[0];
        uint256 prevAsk = slots[1];

        // Initialize if needed
        if (prevBid == 0 && prevAsk == 0) {
            prevBid = bpsToWad(30);
            prevAsk = bpsToWad(30);
        }

        // Current spot price from reserves
        uint256 price = wdiv(trade.reserveY, trade.reserveX);
        uint256 lastPrice = slots[2];

        // --- Volatility EMA: |ΔP| / P ---
        uint256 vol = slots[3];
        uint256 relMove = 0;
        if (lastPrice != 0) {
            uint256 diff = absDiff(price, lastPrice);
            relMove = wdiv(diff, lastPrice);
        }

        uint256 alphaVol = 95e16; // 0.95 in WAD
        if (vol == 0) {
            vol = relMove;
        } else {
            uint256 oneMinusVol = WAD - alphaVol;
            vol = wmul(vol, alphaVol) + wmul(relMove, oneMinusVol);
        }

        // --- Flow intensity EMA: amountY / reserveY ---
        uint256 intensity = slots[4];
        uint256 tradeRatio = wdiv(trade.amountY, trade.reserveY);
        uint256 alphaInt = 9e17; // 0.9 in WAD
        if (intensity == 0) {
            intensity = tradeRatio;
        } else {
            uint256 oneMinusInt = WAD - alphaInt;
            intensity = wmul(intensity, alphaInt) + wmul(tradeRatio, oneMinusInt);
        }

        // --- Regime-dependent target mid spread (in WAD) ---
        uint256 baseMid = bpsToWad(30);
        uint256 targetMid = baseMid;

        // Volatility thresholds (~0.05% and ~0.2% per step)
        uint256 lowVolThresh = WAD / 2000;
        uint256 highVolThresh = WAD / 500;

        if (vol < lowVolThresh) {
            // Very stable prices: can afford slightly wider spread
            targetMid = targetMid + bpsToWad(8);
        } else if (vol > highVolThresh) {
            // Choppy prices: tighten to reduce arb losses
            uint256 adjust = bpsToWad(8);
            if (targetMid > adjust) {
                targetMid = targetMid - adjust;
            } else {
                targetMid = targetMid / 2;
            }
        }

        // Intensity thresholds (~0.05% and ~0.2% of reserves)
        uint256 lowIntThresh = WAD / 2000;
        uint256 highIntThresh = WAD / 500;

        if (intensity < lowIntThresh) {
            // Very quiet market: narrow a bit to win scarce flow
            uint256 adjustInt = bpsToWad(3);
            if (targetMid > adjustInt) {
                targetMid = targetMid - adjustInt;
            }
        } else if (intensity > highIntThresh) {
            // Heavy retail flow: widen slightly to harvest more edge
            targetMid = targetMid + bpsToWad(3);
        }

        // Smooth mid-fee toward target (max 2bps change per trade)
        uint256 mid;
        {
            uint256 sum = prevBid + prevAsk;
            mid = sum == 0 ? baseMid : sum / 2;
        }
        uint256 step = bpsToWad(2);
        if (mid > targetMid + step) {
            mid = mid - step;
        } else if (mid + step < targetMid) {
            mid = mid + step;
        } else {
            mid = targetMid;
        }

        // --- Inventory-aware skew between bid and ask ---
        // Value X in Y terms, using current price
        uint256 valueX = wmul(trade.reserveX, price);
        uint256 valueY = trade.reserveY;
        uint256 totalValue = valueX + valueY;

        bool longX = false;
        uint256 skew = 0;
        if (totalValue > 0) {
            uint256 shareX = wdiv(valueX, totalValue); // fraction of portfolio in X
            uint256 half = WAD / 2;
            uint256 imbalanceThreshold = WAD / 50; // 2% threshold

            if (shareX > half + imbalanceThreshold) {
                // Overweight X: prefer selling X (cheap ask, expensive bid)
                longX = true;
                skew = bpsToWad(7);
            } else if (shareX + imbalanceThreshold < half) {
                // Overweight Y: prefer buying X (cheap bid, expensive ask)
                longX = false;
                skew = bpsToWad(7);
            }
        }

        uint256 bidFee;
        uint256 askFee;

        if (skew == 0) {
            bidFee = mid;
            askFee = mid;
        } else if (longX) {
            bidFee = mid + skew;
            askFee = mid > skew ? mid - skew : mid / 2;
        } else {
            askFee = mid + skew;
            bidFee = mid > skew ? mid - skew : mid / 2;
        }

        // Global bounds and clamping
        uint256 minFee = bpsToWad(5);
        uint256 maxFee = bpsToWad(80);

        if (bidFee < minFee) bidFee = minFee;
        if (askFee < minFee) askFee = minFee;
        if (bidFee > maxFee) bidFee = maxFee;
        if (askFee > maxFee) askFee = maxFee;

        bidFee = clampFee(bidFee);
        askFee = clampFee(askFee);

        // Persist state for next trade
        slots[0] = bidFee;
        slots[1] = askFee;
        slots[2] = price;
        slots[3] = vol;
        slots[4] = intensity;

        return (bidFee, askFee);
    }

    function getName() external pure override returns (string memory) {
        return "StarterStrategy";
    }


}
