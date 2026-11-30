// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title AGC Burn Check-In V4 （燃烧签到 · Chainlink VRF 抽奖版 · 封版规则）
/// @notice Daily check-in game on BSC, paid in AGC. Sealed rules:
///         - Check-in fee is 350,000 AGC, once per game day. A game day is a
///           UTC day (starts 08:00 Beijing time). Check-in closes at 23:30 UTC
///           (07:30 Beijing next day); after that the day is sealed.
///         - Of each fee, 20% (70,000 AGC) is burned immediately (sent straight
///           to 0x...dEaD), 2% (7,000 AGC) goes to a fixed ops wallet (it pays
///           for the Chainlink VRF service and the daily draw gas), and the
///           remaining 78% (273,000 AGC) becomes that day's prize pool.
///         - The draw uses Chainlink VRF v2.5 (verifiable randomness, native
///           BNB payment). From a finished day's check-in list it draws, in
///           order: 1 grand prize (70% of the effective pool), up to 5 second
///           prizes (splitting the remaining 30% equally), then up to 3
///           "one more draw" consolation winners from the non-winners, who
///           receive a free check-in credit instead of AGC. Everyone else gets
///           nothing ("thanks for playing"). If a day has fewer check-ins,
///           tiers shrink to the actual headcount; un-awarded shares and
///           integer-division remainders roll into a global `rollover` that
///           tops up the next finalized draw's effective pool.
///         - Prize winners claim within 3 days of the draw fulfillment day;
///           after that, anyone can call sweep(day) to burn the unclaimed
///           prizes to the dead address.
///         - Points and consecutive-day streaks are tracked on-chain.
///         - No owner, no admin, no withdrawal function, not upgradeable.
///           Funds can only leave through claim() and sweep().
///
/// @dev Chainlink VRF v2.5 integration is inlined in this single file (the
///      minimal IVRFCoordinatorV2Plus interface and a minimal consumer base
///      equivalent to VRFConsumerBaseV2Plus) so the file compiles and can be
///      source-verified standalone, with no external imports. Coordinator,
///      keyHash and subscription id are constructor parameters, injected at
///      deployment time.

interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

/// @dev Minimal Chainlink VRF v2.5 coordinator interface (only what we call).
interface IVRFCoordinatorV2Plus {
    struct RandomWordsRequest {
        bytes32 keyHash;
        uint256 subId;
        uint16 requestConfirmations;
        uint32 callbackGasLimit;
        uint32 numWords;
        bytes extraArgs;
    }

    function requestRandomWords(RandomWordsRequest calldata req) external returns (uint256 requestId);
}

/// @dev Minimal equivalent of Chainlink's VRFConsumerBaseV2Plus: the
///      coordinator calls rawFulfillRandomWords; only the coordinator may.
abstract contract VRFConsumerBaseV2PlusMinimal {
    address internal immutable s_vrfCoordinator;

    error OnlyCoordinatorCanFulfill(address have, address want);

    constructor(address vrfCoordinator) {
        s_vrfCoordinator = vrfCoordinator;
    }

    function fulfillRandomWords(uint256 requestId, uint256[] calldata randomWords) internal virtual;

    function rawFulfillRandomWords(uint256 requestId, uint256[] calldata randomWords) external {
        if (msg.sender != s_vrfCoordinator) {
            revert OnlyCoordinatorCanFulfill(msg.sender, s_vrfCoordinator);
        }
        fulfillRandomWords(requestId, randomWords);
    }
}

contract AgcBurnCheckInV4 is VRFConsumerBaseV2PlusMinimal {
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
    uint256 public constant CLAIM_WINDOW = 3;              // days after the draw fulfillment day
    uint256 public constant SECOND_PRIZES = 5;
    uint256 public constant REDRAW_PRIZES = 3;

    // ---- Chainlink VRF v2.5 configuration (injected at deployment) ----
    bytes32 public immutable s_keyHash;
    uint256 public immutable s_subId;
    uint16 public constant REQUEST_CONFIRMATIONS = 3;
    uint32 public constant CALLBACK_GAS_LIMIT = 500000;
    uint32 public constant NUM_WORDS = 1;

    enum DrawState { None, Pending, Done }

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
    mapping(uint256 => address[]) public dayUsers;                 // day => check-in list (draw population)
    mapping(uint256 => uint256) public poolByDay;                  // day => pool contributed that day
    mapping(uint256 => uint256) public countByDay;                 // day => number of check-ins

    // ---- per-day draw data ----
    mapping(uint256 => DrawState) public drawState;                // day => draw state
    mapping(uint256 => uint256) public drawRequestId;              // day => live VRF request id
    mapping(uint256 => uint256) public reqToDay;                   // VRF request id => day
    mapping(uint256 => address[]) public winners;                  // day => [grand, second...] in draw order
    mapping(uint256 => address[]) public redrawWinners;            // day => "one more draw" winners
    mapping(uint256 => mapping(address => bool)) public pickedSet; // day => user => already drawn (any tier)
    mapping(uint256 => mapping(address => uint256)) public prizeOfUser; // day => user => prize (0 = none)
    mapping(uint256 => uint256) public allocated;                  // day => total prize allocated (grand + seconds)
    mapping(uint256 => uint256) public drawFulfillDay;             // day => game day on which the draw landed
    mapping(uint256 => mapping(address => bool)) public claimed;   // day => user => claimed
    mapping(uint256 => uint256) public claimedTotal;               // day => total prize claimed
    mapping(uint256 => bool) public swept;                         // day => expired remainder burned

    // ---- free check-in credits ("one more draw" prize) ----
    // Value = the game day on which the draw that granted the credit landed.
    // Usable on that day and the next one; afterwards it silently expires.
    mapping(address => uint256) public freeCreditDay;

    event CheckIn(
        address indexed user, uint256 day, uint256 newPoints, uint256 newStreak, bool usedFreeCredit,
        uint256 burnAmount, uint256 opsAmount, uint256 poolAmount
    );
    event DrawRequested(uint256 day, uint256 requestId);
    event DrawFinalized(uint256 day, address[] winnerList, address[] redrawList, uint256 allocatedTotal);
    event Claim(address indexed user, uint256 day, uint256 amount);
    event Sweep(uint256 day, uint256 amount);

    constructor(address vrfCoordinator, bytes32 keyHash_, uint256 subId_, address opsWallet)
        VRFConsumerBaseV2PlusMinimal(vrfCoordinator)
    {
        require(opsWallet != address(0), "OPS_ZERO");
        s_keyHash = keyHash_;
        s_subId = subId_;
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

        // A free credit granted by a draw that landed today or yesterday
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

    /// @notice Request the VRF draw for a finished day. Permissionless.
    ///         If a previous request is still unfulfilled a full day after
    ///         the day ended (currentDay > day + 1), calling again issues a
    ///         fresh request that supersedes the stale one.
    function requestDraw(uint256 day) external {
        uint256 curDay = _today();
        require(curDay > day, "DAY_NOT_OVER");
        require(countByDay[day] > 0, "NO_CHECKINS");
        DrawState st = drawState[day];
        require(st != DrawState.Done, "ALREADY_DRAWN");
        if (st == DrawState.Pending) {
            require(curDay > day + 1, "DRAW_IN_PROGRESS");
        }
        // Native (BNB) payment via VRF ExtraArgsV1: tag || abi.encode(nativePayment=true).
        bytes memory extraArgs = abi.encodeWithSelector(
            bytes4(keccak256("VRF ExtraArgsV1")), abi.encode(true)
        );
        uint256 requestId = IVRFCoordinatorV2Plus(s_vrfCoordinator).requestRandomWords(
            IVRFCoordinatorV2Plus.RandomWordsRequest({
                keyHash: s_keyHash,
                subId: s_subId,
                requestConfirmations: REQUEST_CONFIRMATIONS,
                callbackGasLimit: CALLBACK_GAS_LIMIT,
                numWords: NUM_WORDS,
                extraArgs: extraArgs
            })
        );
        drawRequestId[day] = requestId;
        reqToDay[requestId] = day;
        drawState[day] = DrawState.Pending;
        emit DrawRequested(day, requestId);
    }

    /// @dev Chainlink VRF callback. Expands the single random word locally
    ///      (keccak chain) and draws, in order: grand prize, second prizes,
    ///      then "one more draw" free-credit winners from the non-winners.
    function fulfillRandomWords(uint256 requestId, uint256[] calldata randomWords) internal override {
        uint256 day = reqToDay[requestId];
        // Ignore stale fulfillments (superseded re-requests) and swept days.
        require(drawState[day] == DrawState.Pending && drawRequestId[day] == requestId, "STALE_REQUEST");
        require(!swept[day], "SWEPT");

        uint256 count = countByDay[day];
        (uint256 grandPrize, uint256 eachSecond, uint256 nSecond, uint256 nRedraw) = _planPrizes(day, count);
        _drawWinners(day, randomWords[0], count, 1 + nSecond + nRedraw, nSecond, grandPrize, eachSecond, _today());
        drawFulfillDay[day] = _today();
        drawState[day] = DrawState.Done;
        emit DrawFinalized(day, winners[day], redrawWinners[day], allocated[day]);
    }

    /// @dev Computes tier sizes and prize amounts for a draw and settles
    ///      the day's allocation against the global rollover.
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
    ///      with the next nonce.
    function _drawWinners(
        uint256 day,
        uint256 seed,
        uint256 count,
        uint256 totalPicks,
        uint256 nSecond,
        uint256 grandPrize,
        uint256 eachSecond,
        uint256 fulfillDay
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
                freeCreditDay[cand] = fulfillDay; // credit anchored to the fulfillment day
            }
            picked += 1;
        }
    }

    /// @notice Prize winners claim within CLAIM_WINDOW days of the draw
    ///         fulfillment day.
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

    /// @notice After the claim window, anyone can burn a drawn day's
    ///         unclaimed prizes. Safety valve: a day that was never drawn
    ///         can be swept 4+ days after it ended, burning its whole pool,
    ///         so funds can never be locked forever. Runs at most once.
    function sweep(uint256 day) external {
        require(!swept[day], "ALREADY_SWEPT");
        uint256 amount;
        if (drawState[day] == DrawState.Done) {
            require(_today() > drawFulfillDay[day] + CLAIM_WINDOW, "WINDOW_OPEN");
            amount = allocated[day] - claimedTotal[day];
        } else {
            require(_today() > day + 4, "WINDOW_OPEN");
            amount = poolByDay[day];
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
