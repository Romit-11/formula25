// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";

interface IERC20 {
  function transferFrom(address from, address to, uint256 amount) external returns (bool);
  function transfer(address to, uint256 amount) external returns (bool);
  function balanceOf(address account) external view returns (uint256);
}

contract RaceBid is ReentrancyGuard, Ownable, Pausable {
  IERC20 public immutable stakeToken;

  enum Phase { Commit, Reveal, Settled }
  Phase public phase;

  uint256 public commitEnd;
  uint256 public revealEnd;
  bytes32 public raceId;

  uint256 public minStake = 10e18;
  uint256 public maxStake = 1000e18;
  uint256 public perAddressCap = 2000e18;

  struct Bet {
    uint256 amount;
    bytes32 choiceHash;       // keccak256(abi.encode(outcome, salt, amount, msg.sender))
    bool revealed;
    bytes32 revealedOutcome;  // keccak256(abi.encode(p1, p2, p3))
    bytes32 salt;
    bool claimed;
  }

  mapping(address => Bet[]) public bets;
  mapping(address => uint256) public addressTotal;
  mapping(bytes32 => uint256) public poolByOutcome;

  bytes32 public officialOutcome;
  bool public settled;

  event Committed(address indexed user, uint256 idx, bytes32 commitment, uint256 amount);
  event Revealed(address indexed user, uint256 idx, bytes32 outcome, uint256 amount);
  event Settled(bytes32 outcome);
  event Payout(address indexed user, uint256 amount);

  constructor(
    IERC20 _stakeToken,
    bytes32 _raceId,
    uint256 _commitEnd,
    uint256 _revealEnd
  ) Ownable(msg.sender) {
    require(_commitEnd < _revealEnd, "windows");
    stakeToken = _stakeToken;
    raceId = _raceId;
    commitEnd = _commitEnd;
    revealEnd = _revealEnd;
    phase = Phase.Commit;
  }

  function pause() external onlyOwner { _pause(); }
  function unpause() external onlyOwner { _unpause(); }

  function setCaps(uint256 _min, uint256 _max, uint256 _cap) external onlyOwner {
    require(_min > 0 && _min <= _max, "caps");
    minStake = _min;
    maxStake = _max;
    perAddressCap = _cap;
  }

  // commitment = keccak256(abi.encode(outcome, salt, amount, msg.sender))
  function commit(bytes32 commitment, uint256 amount) external whenNotPaused nonReentrant {
    require(block.timestamp <= commitEnd && phase == Phase.Commit, "commit closed");
    require(amount >= minStake && amount <= maxStake, "stake bounds");
    require(addressTotal[msg.sender] + amount <= perAddressCap, "cap");
    require(stakeToken.transferFrom(msg.sender, address(this), amount), "transferFrom");

    Bet memory b;
    b.amount = amount;
    b.choiceHash = commitment;
    bets[msg.sender].push(b);
    addressTotal[msg.sender] += amount;

    emit Committed(msg.sender, bets[msg.sender].length - 1, commitment, amount);
  }

  function reveal(uint256 idx, bytes32 outcome, bytes32 salt) external whenNotPaused nonReentrant {
    require(phase != Phase.Settled, "settled");
    require(block.timestamp > commitEnd && block.timestamp <= revealEnd, "reveal window");
    if (phase == Phase.Commit) phase = Phase.Reveal;

    Bet storage b = bets[msg.sender][idx];
    require(!b.revealed, "already");
    require(keccak256(abi.encode(outcome, salt, b.amount, msg.sender)) == b.choiceHash, "bad reveal");

    b.revealed = true;
    b.revealedOutcome = outcome;
    b.salt = salt;

    poolByOutcome[outcome] += b.amount;
    emit Revealed(msg.sender, idx, outcome, b.amount);
  }

  function settle(bytes32 outcome) external whenNotPaused nonReentrant onlyOwner {
    require(block.timestamp > revealEnd, "not yet");
    require(!settled, "done");
    officialOutcome = outcome;
    phase = Phase.Settled;
    settled = true;
    emit Settled(outcome);
  }

  function claim(uint256 idx) external nonReentrant {
    require(phase == Phase.Settled && settled, "not settled");
    Bet storage b = bets[msg.sender][idx];
    require(b.revealed, "not revealed");
    require(!b.claimed, "claimed");

    if (b.revealedOutcome != officialOutcome) {
      b.claimed = true; // mark as processed even if lost
      return;
    }

    uint256 winPool = poolByOutcome[officialOutcome];
    require(winPool > 0, "no winners");

    uint256 total = stakeToken.balanceOf(address(this));
    uint256 payout = (total * b.amount) / winPool;

    b.claimed = true;
    require(stakeToken.transfer(msg.sender, payout), "transfer");
    emit Payout(msg.sender, payout);
  }
}
