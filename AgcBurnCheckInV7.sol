// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title AGC Burn Check-In V7 （燃烧签到 · 区块哈希抽奖版 · 零外部依赖）
/// @notice Daily check-in game on BSC, paid in AGC. Game rules are identical
///         to V4–V6:
///         - Check-in fee is 350,000 AGC, once per game day. A game day is a
///           UTC day (starts 08:00 Beijing time). Check-in closes at 23:30 UTC
///           (07:30 Beijing next day); after that the day is sealed.
///         - Of each fee, 20% (70,000 AGC) is burned immediately (sent straight
///           to 0x...dEaD), 2% (7,000 AGC) goes to a fixed ops wallet (it pays
///           for the daily draw gas), and the remaining 78% (273,000 AGC)
///           becomes that day's prize pool.
///         - From a finished day's check-in list the draw picks, in order:
///           1 grand prize (70% of the effective pool), up to 5 second prizes
///           (splitting the remaining 30% equally), then up to 3 "one more
///           draw" consolation winners from the non-winners, who receive a
///           free check-in credit instead of AGC. Everyone else gets nothing
///           ("thanks for playing"). If a day has fewer check-ins, tiers
///           shrink to the actual headcount; un-awarded shares and
///           integer-division remainders roll into a global `rollover` that
///           tops up the next finalized draw's effective pool.
///         - Prize winners claim within 3 days of the draw settlement day;
///           after that, anyone can call sweep(day) to burn the unclaimed
///           prizes to the dead address.
///         - Points and consecutive-day streaks are tracked on-chain.
///         - No owner, no admin, no withdrawal function, not upgradeable.
///           Funds can only leave through claim(), refund() and sweep().
///
/// @dev What changed vs V6 (2026-12-02): ONLY the randomness source. V4/V5
///      were bricked by a malformed VRF extraArgs; V6 fixed that, but its
///      first mainnet draw was never fulfilled: Chainlink nodes only serve
///      a request when the subscription balance covers the worst-case cost
///      (gas lane cap 200 gwei x (verification gas + the full 500,000
///      callback limit) x 1.6 native premium ≈ 0.12–0.22 BNB), while the
///      subscription held only 0.001 BNB. V7 therefore drops the external
///      oracle entirely and derives the draw seed from a FUTURE BLOCK HASH:
///        1. requestDraw(day) pins targetBlock = block.number + 30
///           (≈14 seconds ahead on BSC). The block does not exist yet, so
///           its hash is unknowable to everyone at pin time.
///        2. revealDraw(day), callable once the target block exists and
///           within the 256-block blockhash window, stores
///           seed = keccak256(blockhash(targetBlock), day, this contract)
///           and marks the day Ready. If the window is missed,
///           retargetDraw(day) pins a fresh future block — the seed can
///           never be ground in advance, because every target is pinned
///           before it exists and re-pinning is only possible after the
///           previous target's hash has expired unrevealed.
///        3. settleDraw(day) is unchanged from V6: permissionless,
///           deterministic from the stored seed, runs exactly once.
///      Honest trust note: a block producer could in theory withhold a
///      block whose hash favors someone else, but withholding forfeits the
///      block reward — orders of magnitude more than this game's daily
///      pool (≈819,000 AGC ≈ a few USDT). At this pool size the attack is
///      irrational; the trade-off buys zero external fees, zero deposits
///      and zero third-party liveness risk. The void/refund safety valve
///      is unchanged: a Requested day that is never revealed can be voided
///      after day+3 and every paid participant refunds the 273,000 AGC
///      pool part. Prize planning and winner sampling are byte-for-byte
///      the V4 logic.

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

contract AgcBurnCheckInV7 {
    IERC20 public constant AGC = IERC20(0x63dea5aCdbE1F27c968907D08610A5f0A0284bA6);
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 public constant FEE = 350000 * 10 ** 18;       // 350,000 AGC per check-in (decimals = 18)
    uint256 public constant BURN_PART = 70000 * 10 ** 18;  // 20% burned instantly
    uint256 public constant OPS_PART = 7000 * 10 ** 18;    // 2% ops fee to the ops wallet
    uint256 public constant POOL_PART = 273000 * 10 ** 18; // 78% into the day's pool

    /// @notice Fixed ops-fee recipient, injected at deployment. It is only a
    ///         payment address: it has no privileges, cannot change any rule
    ///         and cannot touch the prize pool.
    ///         Deployment value: 0xa4198e4A828ED417AFf4DF55Eef9fFBFB6d4F2e2.
    address public immutable OPS;
    uint256 public constant CHECKIN_CUTOFF = 84600;        // 23:30 UTC, seconds into the day
    uint256 public constant CLAIM_WINDOW = 3;              // days after the draw settlement day
    uint256 public constant SECOND_PRIZES = 5;
    uint256 public constant REDRAW_PRIZES = 3;

    // ---- blockhash draw configuration ----
    /// @notice Blocks between requestDraw and the pinned target block
    ///         (≈14 s on BSC at ~0.45 s/block). The target block does not
    ///         exist at pin time, so its hash is unknowable in advance.
    uint256 public constant TARGET_DELAY = 30;
    /// @notice blockhash() reaches back at most 256 blocks; a reveal must
    ///         land inside that window or the day is re-targeted.
    uint256 public constant HASH_WINDOW = 256;

    enum DrawState { None, Requested, Ready, Done, Voided }

    // ---- player stats ----
    mapping(address => uint256) public points;
    mapping(address => uint256) public streak;
    mapping(address => uint256) public lastDay;
    mapping(address => bool) public registered;
    address[] public users;

    // ---- global accounting ----
    uint256 public totalBurned;
    uint256 public totalOpsCollected; // cumulative 2% ops fees paid out to OPS
    uint256 public rollover; // un-awarded shares + division remainders, tops up the next draw

    // ---- per-day game data ----
    mapping(uint256 => mapping(address => bool)) public checkedIn; // day => user => done
    mapping(uint256 => mapping(address => bool)) public paidCheckIn; // day => user => fee paid in AGC (not a free credit)
    mapping(uint256 => address[]) public dayUsers;                 // day => check-in list (draw population)
    mapping(uint256 => uint256) public poolByDay;                  // day => pool contributed that day
    mapping(uint256 => uint256) public countByDay;                 // day => number of check-ins

    // ---- per-day draw data ----
    mapping(uint256 => DrawState) public drawState;                // day => draw state
    mapping(uint256 => uint256) public drawTargetBlock;            // day => pinned future block whose hash seeds the draw
    mapping(uint256 => uint256) public drawSeed;                   // day => stored draw seed (from the target block hash)
    mapping(uint256 => uint256) public drawReadyDay;               // day => game day the seed was revealed
    mapping(uint256 => address[]) public winners;                  // day => [grand, second...] in draw order
    mapping(uint256 => address[]) public redrawWinners;            // day => "one more draw" winners
    mapping(uint256 => mapping(address => bool)) public pickedSet; // day => user => already drawn (any tier)
    mapping(uint256 => mapping(address => uint256)) public prizeOfUser; // day => user => prize (0 = none)
    mapping(uint256 => uint256) public allocated;                  // day => total prize allocated (grand + seconds)
    mapping(uint256 => uint256) public drawFulfillDay;             // day => game day on which the draw was settled
    mapping(uint256 => mapping(address => bool)) public claimed;   // day => user => claimed
    mapping(uint256 => uint256) public claimedTotal;               // day => total prize claimed
    mapping(uint256 => bool) public swept;                         // day => expired remainder burned

    // ---- void / refund accounting ----
    mapping(uint256 => mapping(address => bool)) public refundClaimed; // day => user => refund taken
    mapping(uint256 => uint256) public refundedTotal;                  // day => total pool refunded

    // ---- free check-in credits ("one more draw" prize) ----
    // Value = the game day on which the draw that granted the credit was
    // settled. Usable on that day and the next one; afterwards it silently
    // expires.
    mapping(address => uint256) public freeCreditDay;

    event CheckIn(
        address indexed user, uint256 day, uint256 newPoints, uint256 newStreak, bool usedFreeCredit,
        uint256 burnAmount, uint256 opsAmount, uint256 poolAmount
    );
    event DrawRequested(uint256 day, uint256 targetBlock);
    event DrawRetargeted(uint256 day, uint256 targetBlock);
    event DrawReady(uint256 day);
    event DrawFinalized(uint256 day, address[] winnerList, address[] redrawList, uint256 allocatedTotal);
    event DayVoided(uint256 day);
    event Refund(uint256 day, address indexed user, uint256 amount);
    event Claim(address indexed user, uint256 day, uint256 amount);
    event Sweep(uint256 day, uint256 amount);

    constructor(address opsWallet) {
        require(opsWallet != address(0), "OPS_ZERO");
        OPS = opsWallet;
    }

    function _today() internal view returns (uint256) {
        return block.timestamp / 86400; // UTC day number (= game day, starts 08:00 Beijing)
    }

    function _checkinOpen() internal view returns (bool) {
        return block.timestamp % 86400 < CHECKIN_CUTOFF;
    }

    function checkIn() external {
        uint256 day = _today();
        require(_checkinOpen(), "CHECKIN_CLOSED");
        require(!checkedIn[day][msg.sender], "ALREADY_TODAY");

        // A free credit granted by a draw that was settled today or yesterday
        // pays this check-in's fee. Consume it first.
        uint256 credit = freeCreditDay[msg.sender];
        bool free = credit != 0 && (credit == day || credit + 1 == day);
        if (free) {
            freeCreditDay[msg.sender] = 0;
        } else {
            // Three-way split of the 350,000 AGC fee: 20% burned straight to
            // the dead address, 2% ops fee to the ops wallet, 78% into
            // today's prize pool.
            require(AGC.transferFrom(msg.sender, DEAD, BURN_PART), "BURN_FAILED");
            require(AGC.transferFrom(msg.sender, OPS, OPS_PART), "OPS_FAILED");
            require(AGC.transferFrom(msg.sender, address(this), POOL_PART), "POOL_FAILED");
            poolByDay[day] += POOL_PART;
            totalBurned += BURN_PART;
            totalOpsCollected += OPS_PART;
            paidCheckIn[day][msg.sender] = true;
        }

        checkedIn[day][msg.sender] = true;
        dayUsers[day].push(msg.sender);
        countByDay[day] += 1;

        bool isNew = !registered[msg.sender];
        if (isNew) {
            registered[msg.sender] = true;
            users.push(msg.sender);
        }
        if (!isNew && lastDay[msg.sender] + 1 == day) {
            streak[msg.sender] += 1;
        } else {
            streak[msg.sender] = 1;
        }
        lastDay[msg.sender] = day;
        points[msg.sender] += 1;
        emit CheckIn(
            msg.sender, day, points[msg.sender], streak[msg.sender], free,
            free ? 0 : BURN_PART, free ? 0 : OPS_PART, free ? 0 : POOL_PART
        );
    }

    /// @notice Open the draw for a finished day by pinning a future block
    ///         whose hash will seed it. Permissionless. A day can be
    ///         requested exactly once: the pin can never be re-rolled while
    ///         its hash is still revealable (see retargetDraw).
    function requestDraw(uint256 day) external {
        uint256 curDay = _today();
        require(curDay > day, "DAY_NOT_OVER");
        require(countByDay[day] > 0, "NO_CHECKINS");
        require(drawState[day] == DrawState.None, "ALREADY_REQUESTED");
        drawTargetBlock[day] = block.number + TARGET_DELAY;
        drawState[day] = DrawState.Requested;
        emit DrawRequested(day, drawTargetBlock[day]);
    }

    /// @notice Reveal the pinned block's hash as the draw seed and mark
    ///         the day Ready. Permissionless. Must be called after the
    ///         target block exists and within HASH_WINDOW blocks of it —
    ///         the only window in which blockhash() can still read it.
    ///         The seed mixes in the day and this contract's address, so
    ///         the same block hash can never seed two different draws.
    function revealDraw(uint256 day) external {
        require(drawState[day] == DrawState.Requested, "NOT_REQUESTED");
        uint256 target = drawTargetBlock[day];
        require(block.number > target, "TOO_EARLY");
        require(block.number <= target + HASH_WINDOW, "WINDOW_MISSED");
        bytes32 h = blockhash(target);
        require(h != bytes32(0), "NO_HASH");
        drawSeed[day] = uint256(keccak256(abi.encodePacked(h, day, address(this))));
        drawReadyDay[day] = _today();
        drawState[day] = DrawState.Ready;
        emit DrawReady(day);
    }

    /// @notice Re-pin a fresh future block when the original target's hash
    ///         window has expired unrevealed. Permissionless. Only possible
    ///         once the old hash is permanently unreadable, so re-pinning
    ///         can never be used to grind for a favorable seed: every new
    ///         target is again pinned before it exists.
    function retargetDraw(uint256 day) external {
        require(drawState[day] == DrawState.Requested, "NOT_REQUESTED");
        require(block.number > drawTargetBlock[day] + HASH_WINDOW, "WINDOW_OPEN");
        drawTargetBlock[day] = block.number + TARGET_DELAY;
        emit DrawRetargeted(day, drawTargetBlock[day]);
    }

    /// @notice Run the draw for a day whose seed has been revealed.
    ///         Permissionless and deterministic: the outcome depends only on
    ///         the stored word and the day's check-in list, so anyone can
    ///         settle it, it can succeed exactly once, and calling it again
    ///         can never change the result.
    function settleDraw(uint256 day) external {
        require(drawState[day] == DrawState.Ready, "NOT_READY");
        drawState[day] = DrawState.Done; // set first: the draw runs exactly once
        uint256 count = countByDay[day];
        (uint256 grandPrize, uint256 eachSecond, uint256 nSecond, uint256 nRedraw) = _planPrizes(day, count);
        uint256 settleDay = _today();
        _drawWinners(day, drawSeed[day], count, 1 + nSecond + nRedraw, nSecond, grandPrize, eachSecond, settleDay);
        drawFulfillDay[day] = settleDay;
        emit DrawFinalized(day, winners[day], redrawWinners[day], allocated[day]);
    }

    /// @notice Void a day whose draw was never revealed: once the
    ///         current day is past day+3 and the day is still Requested,
    ///         anyone can mark it void. Participants then refund() their
    ///         pool part. A reveal arriving after voiding is impossible
    ///         (revealDraw requires the Requested state).
    function voidDay(uint256 day) external {
        require(drawState[day] == DrawState.Requested, "NOT_REQUESTED");
        require(_today() > day + 3, "TOO_EARLY");
        drawState[day] = DrawState.Voided;
        emit DayVoided(day);
    }

    /// @notice Take back exactly the 273,000 AGC pool part of a paid
    ///         check-in on a voided day. The 20% burn and 2% ops parts were
    ///         already spent at check-in time and are not refundable. Free
    ///         (credit) check-ins paid nothing and get nothing.
    function refund(uint256 day) external {
        require(drawState[day] == DrawState.Voided, "NOT_VOIDED");
        require(!swept[day], "SWEPT");
        require(paidCheckIn[day][msg.sender], "NOT_PAID");
        require(!refundClaimed[day][msg.sender], "ALREADY_REFUNDED");
        refundClaimed[day][msg.sender] = true;
        refundedTotal[day] += POOL_PART;
        require(AGC.transfer(msg.sender, POOL_PART), "REFUND_FAILED");
        emit Refund(day, msg.sender, POOL_PART);
    }

    /// @dev Computes tier sizes and prize amounts for a draw and settles
    ///      the day's allocation against the global rollover.
    ///      (Identical to V4.)
    function _planPrizes(uint256 day, uint256 count)
        internal
        returns (uint256 grandPrize, uint256 eachSecond, uint256 nSecond, uint256 nRedraw)
    {
        uint256 effectivePool = poolByDay[day] + rollover;
        nSecond = count - 1 < SECOND_PRIZES ? count - 1 : SECOND_PRIZES;
        nRedraw = count - 1 - nSecond < REDRAW_PRIZES ? count - 1 - nSecond : REDRAW_PRIZES;
        grandPrize = effectivePool * 70 / 100;
        eachSecond = nSecond > 0 ? (effectivePool - grandPrize) / nSecond : 0;
        uint256 alloc = grandPrize + eachSecond * nSecond;
        allocated[day] = alloc;
        rollover = effectivePool - alloc; // un-awarded shares + remainders roll on
    }

    /// @dev Sequential sampling without replacement: pick #0 is the grand
    ///      prize, picks #1..#nSecond are second prizes, the rest are
    ///      "one more draw" free-credit winners. Duplicates are re-drawn
    ///      with the next nonce. (Identical to V4.)
    function _drawWinners(
        uint256 day,
        uint256 seed,
        uint256 count,
        uint256 totalPicks,
        uint256 nSecond,
        uint256 grandPrize,
        uint256 eachSecond,
        uint256 settleDay
    ) internal {
        uint256 nonce = 0;
        uint256 picked = 0;
        while (picked < totalPicks) {
            uint256 idx = uint256(keccak256(abi.encode(seed, picked, nonce))) % count;
            nonce += 1;
            address cand = dayUsers[day][idx];
            if (pickedSet[day][cand]) continue;
            pickedSet[day][cand] = true;
            if (picked == 0) {
                winners[day].push(cand);
                prizeOfUser[day][cand] = grandPrize;
            } else if (picked <= nSecond) {
                winners[day].push(cand);
                prizeOfUser[day][cand] = eachSecond;
            } else {
                redrawWinners[day].push(cand);
                freeCreditDay[cand] = settleDay; // credit anchored to the settlement day
            }
            picked += 1;
        }
    }

    /// @notice Prize winners claim within CLAIM_WINDOW days of the draw
    ///         settlement day.
    function claim(uint256 day) external {
        require(drawState[day] == DrawState.Done, "NOT_DRAWN");
        require(_today() <= drawFulfillDay[day] + CLAIM_WINDOW, "EXPIRED");
        require(!swept[day], "SWEPT");
        uint256 amount = prizeOfUser[day][msg.sender];
        require(amount > 0, "NOT_WINNER");
        require(!claimed[day][msg.sender], "ALREADY_CLAIMED");
        claimed[day][msg.sender] = true;
        claimedTotal[day] += amount;
        require(AGC.transfer(msg.sender, amount), "CLAIM_FAILED");
        emit Claim(msg.sender, day, amount);
    }

    /// @notice Burn leftover funds of a finished day. Two cases, each runs
    ///         at most once:
    ///         - a settled (Done) day: after the claim window, burn the
    ///           unclaimed prizes;
    ///         - a voided day: after day+30 (a long refund window), burn
    ///           whatever pool part was never refunded.
    ///         Days in any other state always have a live exit (request,
    ///         settle or refund), so their pool can never be swept early.
    function sweep(uint256 day) external {
        require(!swept[day], "ALREADY_SWEPT");
        uint256 amount;
        if (drawState[day] == DrawState.Done) {
            require(_today() > drawFulfillDay[day] + CLAIM_WINDOW, "WINDOW_OPEN");
            amount = allocated[day] - claimedTotal[day];
        } else if (drawState[day] == DrawState.Voided) {
            require(_today() > day + 30, "REFUND_WINDOW_OPEN");
            amount = poolByDay[day] - refundedTotal[day];
        } else {
            revert("NOT_SWEEPABLE");
        }
        swept[day] = true;
        if (amount > 0) {
            totalBurned += amount;
            require(AGC.transfer(DEAD, amount), "SWEEP_FAILED");
        }
        emit Sweep(day, amount);
    }

    // ---------- views ----------
    function pointsOf(address a) external view returns (uint256) { return points[a]; }
    function streakOf(address a) external view returns (uint256) { return streak[a]; }
    function lastDayOf(address a) external view returns (uint256) { return lastDay[a]; }

    function canCheckIn(address a) external view returns (bool) {
        return _checkinOpen() && !checkedIn[_today()][a];
    }

    function totalUsers() external view returns (uint256) { return users.length; }

    function poolOf(uint256 day) external view returns (uint256) { return poolByDay[day]; }
    function countOf(uint256 day) external view returns (uint256) { return countByDay[day]; }
    function todayPool() external view returns (uint256) { return poolByDay[_today()]; }
    function todayCount() external view returns (uint256) { return countByDay[_today()]; }
    function today() external view returns (uint256) { return _today(); }

    /// @notice Winners of a day in draw order, with tiers (1 = grand, 2 = second).
    function winnersOf(uint256 day) external view returns (address[] memory addrs, uint8[] memory tiers) {
        addrs = winners[day];
        tiers = new uint8[](addrs.length);
        for (uint256 i = 0; i < addrs.length; i++) {
            tiers[i] = i == 0 ? 1 : 2;
        }
    }

    function redrawWinnersOf(uint256 day) external view returns (address[] memory) {
        return redrawWinners[day];
    }

    function drawStateOf(uint256 day) external view returns (DrawState) { return drawState[day]; }
    function drawFulfillDayOf(uint256 day) external view returns (uint256) { return drawFulfillDay[day]; }
    function freeCreditDayOf(address a) external view returns (uint256) { return freeCreditDay[a]; }

    function claimable(address user, uint256 day) external view returns (uint256) {
        if (drawState[day] != DrawState.Done) return 0;
        if (_today() > drawFulfillDay[day] + CLAIM_WINDOW) return 0;
        if (swept[day]) return 0;
        if (claimed[day][user]) return 0;
        return prizeOfUser[day][user];
    }

    /// @notice Pool part refundable to a user for a voided day (0 if none).
    function refundable(address user, uint256 day) external view returns (uint256) {
        if (drawState[day] != DrawState.Voided) return 0;
        if (swept[day]) return 0;
        if (!paidCheckIn[day][user]) return 0;
        if (refundClaimed[day][user]) return 0;
        return POOL_PART;
    }

    function getUsers(uint256 offset, uint256 limit) external view returns (address[] memory page) {
        uint256 n = users.length;
        if (offset >= n) return new address[](0);
        uint256 end = offset + limit;
        if (end > n) end = n;
        page = new address[](end - offset);
        for (uint256 i = offset; i < end; i++) {
            page[i - offset] = users[i];
        }
    }
}
