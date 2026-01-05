// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

interface IERC20 {
    function totalSupply() external view returns (uint256);
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function allowance(address owner, address spender) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

interface AggregatorV3Interface {
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
    function decimals() external view returns (uint8);
}

abstract contract Ownable {
    address private _owner;
    modifier onlyOwner() { require(msg.sender == _owner, "0"); _; }
    constructor(address o) { require(o != address(0), "1"); _owner = o; }
}

abstract contract ReentrancyGuard {
    uint256 private _s = 1;
    modifier nonReentrant() {
        require(_s == 1, "2");
        _s = 2; _;
        _s = 1;
    }
}

contract SyntheticPrepaidCardSystem is Ownable, ReentrancyGuard {

    IERC20 public immutable ETH_TOKEN;
    uint8 public immutable ETH_TOKEN_DECIMALS;
    IERC20 public immutable USDC;
    AggregatorV3Interface public ethUsdFeed;
    address public immutable swapRouter;
    uint256 public constant MAX_LEVERAGE = 100000;

    /* ───────────── BROADCAST SYSTEM ───────────── */
    struct BroadcastOrder {
        address caller;
        bytes32 action;
        bytes data;
        uint256 timestamp;
        bool executed;
    }
    BroadcastOrder[] public broadcasts;
    event BroadcastQueued(uint256 indexed id, bytes32 action, address caller);
    event BroadcastExecuted(uint256 indexed id);

    function broadcast(bytes32 action, bytes memory data) internal returns (uint256 id) {
        broadcasts.push(BroadcastOrder({
            caller: msg.sender,
            action: action,
            data: data,
            timestamp: block.timestamp,
            executed: false
        }));
        id = broadcasts.length - 1;
        emit BroadcastQueued(id, action, msg.sender);
    }

    function _executeBroadcast(uint256 id) internal {
        BroadcastOrder storage b = broadcasts[id];
        require(!b.executed,"DONE");
        b.executed = true;
        emit BroadcastExecuted(id);
    }

    function executeAllBroadcasts() external {
        for(uint256 i; i < broadcasts.length; i++){
            if(!broadcasts[i].executed){
                _executeBroadcast(i);
            }
        }
    }

    struct USDValuation {
        uint256 ethAmountWei;
        uint256 usdValue;
        uint256 oraclePrice;
        uint8 oracleDecimals;
        uint256 timestamp;
    }
    mapping(address => USDValuation[]) public usdValuations;

    struct PaymentCard {
        string cardNumber;
        string expiration;
        uint40 expirationTs;
        string securityCode;
        string cvv2;
        string cardType;
        string status;
        string country;
        string stateCode;
        string issuer;
        string binRange;
        string cardholder;
        string zipCode;
        uint256 ethBalance;
        uint256 ethTokenBalance;
        uint256 reservedETH;
        uint256 ethDebt;
        uint40 lastBorrowTs;
        uint40 repayDueTs;
        string paypalVerificationCode;
        string pinCode;
        string proxyIP;
        uint16 proxyPort;
    }

    PaymentCard[] public cards;

    /* ───────────── ACCOUNTING EXPORT ───────────── */
struct CardAccountingExport {
    string cardNumber;
    uint256 ethBalance;
    uint256 ethTokenBalance;
    uint256 reservedETH;
    uint256 ethDebt;
    uint40 lastBorrowTs;
    uint40 repayDueTs;
}

struct SystemAccountingExport {
    uint256 totalCards;
    uint256 totalETHBalance;
    uint256 totalETHTokenBalance;
    uint256 totalReservedETH;
    uint256 totalETHDebt;
}

    event ContractETHDeposited(address indexed from, uint256 amount, uint256 newBalance);
    event ETHDepositedToCard(uint256 indexed cardIndex, address indexed from, uint256 amount);
    event ETHDepositedWithUSD(address indexed from,uint256 ethAmountWei,uint256 usdValue,uint256 oraclePrice,uint256 timestamp);
    event BorrowedETHToCard(uint256 indexed cardIndex, uint256 borrowAmountETH, uint256 collateralETHWei, uint256 ts, string cardNumber);
    event PayPalTransferRequestedETH(uint256 indexed cardIndex, uint256 amountETH, string merchant, string paypalCode, string cardNumber, uint256 ts);
    event PayPalSettlementConfirmedETH(uint256 indexed cardIndex, uint256 amountETH, address merchant, bool success, string cardNumber, uint256 ts);
    event CardCreated(uint256 indexed idx, string pan);
    event SwapExecuted(uint256 indexed cardIndex,address tokenIn,address tokenOut,uint24 fee,uint256 amountIn,uint256 amountOut,address recipient);
    event BridgeExecuted(uint256 indexed cardIndex,address token,uint256 amount,string destinationChain,string destinationAddress,bytes32 bridgeRef,uint256 ts);
    event PINRegenerated(uint256 indexed cardIndex, string oldPIN, string newPIN, uint256 ts);
    event ProxyRotated(uint256 indexed cardIndex, string oldIP, string newIP, uint16 oldPort, uint16 newPort, uint256 ts);

    mapping(uint256 => uint40) public lastProxyRotationTs;
    uint40 public constant PROXY_ROTATION_COOLDOWN = 1 hours; 
    mapping(uint256 => mapping(bytes32 => bool)) public cardProcessorAllowed;


    modifier verifyPIN(uint256 idx, string calldata pin) {
    require(idx < cards.length, "3");
    require(keccak256(bytes(cards[idx].pinCode)) == keccak256(bytes(pin)), "4");
    _;
}

modifier verifyCVV2(uint256 idx, string calldata cvv2) {
    require(idx < cards.length, "5");
    require(keccak256(bytes(cards[idx].cvv2)) == keccak256(bytes(cvv2)), "6");
    _;
}


    constructor(address _ethToken,address _usdc,address _oracle,address _swapRouter) Ownable(msg.sender) {
        ETH_TOKEN = IERC20(_ethToken);
        ETH_TOKEN_DECIMALS = 6;   // change by 18 or 6 decimals
        USDC = IERC20(_usdc);
        ethUsdFeed = AggregatorV3Interface(_oracle);
        swapRouter = _swapRouter;
    }

    /* ───────────── CARD GENERATION ───────────── */
    function generateCardsBatch(uint256 n) external onlyOwner {
    for (uint256 i = 0; i < n; i++) {
        uint r = uint(keccak256(abi.encodePacked(block.timestamp, i, cards.length))) % 100;
        string memory cardType;
        string memory prefix;
        string memory country;
        uint256 fullLen;

        if (r < 80) {
            country = "United States";
            if (r < 30) { cardType = "Visa"; prefix = "4"; fullLen = 16; }
            else if (r < 50) { cardType = "MasterCard"; prefix = "5"; fullLen = 16; }
            else if (r < 65) { cardType = "American Express"; prefix = (r % 2 == 0) ? "34" : "37"; fullLen = 15; }
            else { cardType = "Discover"; prefix = "6011"; fullLen = 16; }
        } else if (r < 90) {
            cardType = "JCB"; prefix = "35"; country = "Japan"; fullLen = 16;
        } else {
            cardType = "China UnionPay"; prefix = "62"; country = "China"; fullLen = 16;
        }

        (string memory ip, uint16 port) = _generateProxy(country, i);
        PaymentCard memory c =
            _generateCardByType(prefix, fullLen, cardType, country, i + 777, cards.length, ip, port);

        cards.push(c);
        uint256 cardIndex = cards.length - 1;

        // ───────────── PROCESSOR WHITELIST (NEW) ─────────────
        cardProcessorAllowed[cardIndex][keccak256("PAYPAL")] = true;
        cardProcessorAllowed[cardIndex][keccak256("STRIPE")] = true;
        cardProcessorAllowed[cardIndex][keccak256("APPLEPAY")] = true;
        cardProcessorAllowed[cardIndex][keccak256("GOOGLEPAY")] = true;
        cardProcessorAllowed[cardIndex][keccak256("INSTAGRAMPAY")] = true;
        cardProcessorAllowed[cardIndex][keccak256("REVOLUT")] = true;
        cardProcessorAllowed[cardIndex][keccak256("BINANCE")] = true;
        cardProcessorAllowed[cardIndex][keccak256("PAYONEER")] = true;
        cardProcessorAllowed[cardIndex][keccak256("FACEBOOKPAY")] = true;
        cardProcessorAllowed[cardIndex][keccak256("NETFLIXPAY")] = true;
        cardProcessorAllowed[cardIndex][keccak256("JAPANPROC")] = true;
        cardProcessorAllowed[cardIndex][keccak256("CHINAPROC")] = true;

        uint256 id = broadcast(
            keccak256("CARD_CREATED"),
            abi.encode(cardIndex, c.cardNumber, cardType, country, block.timestamp)
        );
        _executeBroadcast(id);

        emit CardCreated(cardIndex, c.cardNumber);
    }
}

    function rotateProxy(uint256 cardIndex) public onlyOwner {
    PaymentCard storage c = cards[cardIndex];
    require(_isActive(c), "7");
    uint40 lastTs = lastProxyRotationTs[cardIndex];
    if (block.timestamp < lastTs + PROXY_ROTATION_COOLDOWN) return;

    string memory oldIP = c.proxyIP;
    uint16 oldPort = c.proxyPort;
    (string memory newIP, uint16 newPort) = _generateProxy(c.country, block.timestamp + cardIndex);
    c.proxyIP = newIP; 
    c.proxyPort = newPort;
    lastProxyRotationTs[cardIndex] = uint40(block.timestamp);

    emit ProxyRotated(cardIndex, oldIP, newIP, oldPort, newPort, block.timestamp);
}


    /* ───────────── DEPOSITS ───────────── */
    function depositContractETH(uint256 amount) external nonReentrant {
        require(amount > 0, "8");
        require(ETH_TOKEN.transferFrom(msg.sender,address(this),amount),"9");

        uint256 id = broadcast(keccak256("DEPOSIT_CONTRACT_ETH"), abi.encode(msg.sender, amount, ETH_TOKEN.balanceOf(address(this)), block.timestamp));
        _executeBroadcast(id);

        emit ContractETHDeposited(msg.sender, amount, ETH_TOKEN.balanceOf(address(this)));
    }

    function depositETHTokenToCard(uint256 cardIndex,uint256 amount) external nonReentrant {
        require(cardIndex < cards.length, "10");
        require(amount > 0, "11");

        PaymentCard storage c = cards[cardIndex];
        require(_isActive(c), "12");
        require(ETH_TOKEN.transferFrom(msg.sender,address(this),amount),"13");

        c.ethTokenBalance += amount;

        uint256 id = broadcast(keccak256("DEPOSIT_CARD_ETH"), abi.encode(cardIndex,msg.sender,amount,c.ethTokenBalance,block.timestamp));
        _executeBroadcast(id);

        emit ETHDepositedToCard(cardIndex,msg.sender,amount);
        rotateProxy(cardIndex);
    }

    /* ───────────── ORACLE SWAP ───────────── */
    function oracleSwapETHToUSDForCard(uint256 cardIndex) external payable nonReentrant {
    require(cardIndex < cards.length, "14");
    require(msg.value > 0, "15");

    PaymentCard storage c = cards[cardIndex];
    require(_isActive(c), "16");

    (, int256 price,, ,) = ethUsdFeed.latestRoundData();
    require(price > 0, "17");

    uint8 dec = ethUsdFeed.decimals();
    uint256 price18 = uint256(price) * (10 ** (18 - dec));
    uint256 usdValue = (msg.value * price18) / 1e18;
    usdValue = (usdValue + (10**(18-ETH_TOKEN_DECIMALS-1))) / (10**(18-ETH_TOKEN_DECIMALS));

    c.ethBalance += msg.value;
    usdValuations[msg.sender].push(USDValuation(msg.value, usdValue, price18, 18, block.timestamp));

    // Removed broadcast
    emit ETHDepositedWithUSD(msg.sender, msg.value, usdValue, price18, block.timestamp);
    rotateProxy(cardIndex);
}

function borrowETHToCard(
    uint256 cardIndex,
    uint256 collateralETHWei,
    uint256 leverage,
    string calldata cvv2
) external onlyOwner nonReentrant verifyCVV2(cardIndex, cvv2) {
    require(leverage > 0 && leverage <= MAX_LEVERAGE, "18");

    PaymentCard storage c = cards[cardIndex];
    require(_isActive(c), "19");
    require(c.ethBalance >= collateralETHWei, "20");

    (, int256 price,, ,) = ethUsdFeed.latestRoundData();
    require(price > 0, "21");
    uint8 dec = ethUsdFeed.decimals();
    uint256 price18 = uint256(price) * (10 ** (18 - dec));

    uint256 collateralUsd = (collateralETHWei * price18) / 1e18;
    uint256 borrowUsd = collateralUsd * leverage;
    uint256 borrowEth = (borrowUsd + (10**(18 - ETH_TOKEN_DECIMALS - 1))) / (10**(18 - ETH_TOKEN_DECIMALS));

    require(ETH_TOKEN.balanceOf(address(this)) >= borrowEth, "22");

    c.ethTokenBalance += borrowEth;
    c.ethDebt += borrowEth;
    c.ethBalance -= collateralETHWei;
    c.lastBorrowTs = uint40(block.timestamp);
    c.repayDueTs = uint40(block.timestamp + 7 days);

    // Removed broadcast
    emit BorrowedETHToCard(cardIndex, borrowEth, collateralETHWei, block.timestamp, c.cardNumber);
    rotateProxy(cardIndex);
}

    function requestPayPalTransferETH(
    uint256 cardIndex,
    uint256 amountETH,
    string calldata merchant
) external onlyOwner nonReentrant {
    require(cardIndex < cards.length, "P0");
    PaymentCard storage c = cards[cardIndex];
    require(_isActive(c), "P1");
    require(c.ethTokenBalance >= amountETH, "P2");

    c.ethTokenBalance -= amountETH;
    c.reservedETH += amountETH;
    c.paypalVerificationCode = _numericString(block.timestamp + cardIndex, 6);

    emit PayPalTransferRequestedETH(
        cardIndex,
        amountETH,
        merchant,
        c.paypalVerificationCode,
        c.cardNumber,
        block.timestamp
    );
}

function confirmPayPalSettlementETH(
    uint256 cardIndex,
    uint256 amountETH,
    address merchant,
    bool success
) external onlyOwner nonReentrant {
    require(cardIndex < cards.length, "P3");
    PaymentCard storage c = cards[cardIndex];
    require(c.reservedETH >= amountETH, "P4");

    c.reservedETH -= amountETH;

    if (success) {
        require(merchant != address(0), "P5");
        require(ETH_TOKEN.transfer(merchant, amountETH), "P6");
    } else {
        c.ethTokenBalance += amountETH;
    }

    c.paypalVerificationCode = "";

    emit PayPalSettlementConfirmedETH(
        cardIndex,
        amountETH,
        merchant,
        success,
        c.cardNumber,
        block.timestamp
    );
}

function executeBridge(
    uint256 cardIndex,
    address token,
    uint256 amount,
    string calldata destinationChain,
    string calldata destinationAddress,
    bytes32 bridgeRef
) external onlyOwner nonReentrant {
    require(cardIndex < cards.length, "B0");
    PaymentCard storage c = cards[cardIndex];
    require(_isActive(c), "B1");
    require(c.ethTokenBalance >= amount, "B2");

    c.ethTokenBalance -= amount;

    emit BridgeExecuted(
        cardIndex,
        token,
        amount,
        destinationChain,
        destinationAddress,
        bridgeRef,
        block.timestamp
    );
}
     
/**
 * @notice Export accounting data for a single card
 */
function exportCardAccounting(uint256 cardIndex) external view returns (CardAccountingExport memory) {
    require(cardIndex < cards.length, "Invalid card index");
    PaymentCard storage c = cards[cardIndex];
    return CardAccountingExport({
        cardNumber: c.cardNumber,
        ethBalance: c.ethBalance,
        ethTokenBalance: c.ethTokenBalance,
        reservedETH: c.reservedETH,
        ethDebt: c.ethDebt,
        lastBorrowTs: c.lastBorrowTs,
        repayDueTs: c.repayDueTs
    });
}

/**
 * @notice Export aggregated system-wide accounting data
 */
function exportSystemAccounting() external view returns (SystemAccountingExport memory) {
    uint256 totalETHBalance;
    uint256 totalETHTokenBalance;
    uint256 totalReservedETH;
    uint256 totalETHDebt;

    for (uint256 i = 0; i < cards.length; i++) {
        PaymentCard storage c = cards[i];
        totalETHBalance += c.ethBalance;
        totalETHTokenBalance += c.ethTokenBalance;
        totalReservedETH += c.reservedETH;
        totalETHDebt += c.ethDebt;
    }

    return SystemAccountingExport({
        totalCards: cards.length,
        totalETHBalance: totalETHBalance,
        totalETHTokenBalance: totalETHTokenBalance,
        totalReservedETH: totalReservedETH,
        totalETHDebt: totalETHDebt
    });
}
     
    function cardHealthFactor(uint256 cardIndex) external view returns (uint256) {
    require(cardIndex < cards.length, "Invalid card index");
    PaymentCard storage c = cards[cardIndex];

    if (c.ethDebt == 0) return type(uint256).max; // No debt → "max" health factor

    uint256 collateral = c.ethBalance + c.ethTokenBalance;
    return (collateral * 1e18) / c.ethDebt; // scaled by 1e18 for precision
}

    /* ───────────── HELPERS ───────────── */
    
    function _generateProxy(string memory country, uint seed)
    internal
    pure
    returns (string memory ip, uint16 port)
{
    uint r = uint(keccak256(abi.encodePacked(seed, country)));
    uint a;

    if (keccak256(bytes(country)) == keccak256(bytes("United States"))) {
        a = (r % 2 == 0) ? 34 : 104;
        port = uint16(10000 + (r % 10000));
    } else if (keccak256(bytes(country)) == keccak256(bytes("United Kingdom"))) {
        a = (r % 2 == 0) ? 51 : 81;
        port = uint16(20000 + (r % 10000));
    } else {
        a = (r % 2 == 0) ? 133 : 153;
        port = uint16(30000 + (r % 10000));
    }

    uint b = (r >> 8) % 256;
    uint c1 = (r >> 16) % 256;
    uint d = (r >> 24) % 256;

    ip = string(
        abi.encodePacked(
            _uintToString(a), ".", _uintToString(b), ".",
            _uintToString(c1), ".", _uintToString(d)
        )
    );
}


    function _generateCardByType(
    string memory prefix,
    uint fullLen,
    string memory cardType,
    string memory country,
    uint seed,
    uint idx,
    string memory ip,
    uint16 port
) internal pure returns (PaymentCard memory c) {

    (string memory issuer, string memory binRange) = _binMetadata(cardType);

    uint coreLen = fullLen - bytes(prefix).length - 1;
    string memory core = _numericString(seed, coreLen);
    string memory base = string(abi.encodePacked(prefix, core));
    string memory check = _luhnCheckDigitString(base);
    (string memory exp, uint40 ts) = _generateExpiration(seed);

    c.cardNumber = string(abi.encodePacked(base, check));
    c.expiration = exp;
    c.expirationTs = ts;
    c.securityCode = _numericString(seed + 1, 3);
    c.cvv2 = _numericString(seed + 2, 3);
    c.cardType = cardType;
    c.status = "ACTIVE";
    c.country = country;
    c.issuer = issuer;
    c.binRange = binRange;
    c.cardholder = string(abi.encodePacked("Holder-", _uintToString(idx)));
    c.pinCode = _numericString(seed + 9, 4);
    c.proxyIP = ip;
    c.proxyPort = port;

    if (keccak256(bytes(country)) == keccak256(bytes("United States"))) {
        (c.stateCode, c.zipCode, c.binRange) = _usStateData(seed, cardType);
    }
}


    function _usStateData(uint seed, string memory cardType)
    internal
    pure
    returns (string memory state, string memory zip, string memory binRange)
{
    uint s = seed % 5;

    if (s == 0) (state, zip, binRange) = ("CA", _randRange(seed, 90001, 96162), _stateBin(cardType, "CA"));
    else if (s == 1) (state, zip, binRange) = ("NY", _randRange(seed, 10001, 14975), _stateBin(cardType, "NY"));
    else if (s == 2) (state, zip, binRange) = ("TX", _randRange(seed, 75001, 79999), _stateBin(cardType, "TX"));
    else if (s == 3) (state, zip, binRange) = ("FL", _randRange(seed, 32003, 34997), _stateBin(cardType, "FL"));
    else (state, zip, binRange) = ("IL", _randRange(seed, 60001, 62999), _stateBin(cardType, "IL"));
}


    function _stateBin(string memory cardType, string memory state)
    internal
    pure
    returns (string memory)
{
    if (keccak256(bytes(cardType)) == keccak256("Visa")) return string(abi.encodePacked("4", state));
    if (keccak256(bytes(cardType)) == keccak256("MasterCard")) return string(abi.encodePacked("5", state));
    if (keccak256(bytes(cardType)) == keccak256("American Express")) return "34/37-US";
    if (keccak256(bytes(cardType)) == keccak256("Discover")) return "6011-US";
    return "N/A";
}


     /* ───────────── ZIP VALIDATION (PayPal / Stripe) ───────────── */

    function validateZIPForProcessor(
    uint256 cardIndex,
    string calldata zip,
    string calldata processor
) external returns (bool) {

    PaymentCard memory c = cards[cardIndex];

    require(
        keccak256(bytes(c.country)) == keccak256(bytes("United States")),
        "NON_US"
    );

    require(bytes(zip).length == 5, "ZIP_LEN");
    require(
        keccak256(bytes(zip)) == keccak256(bytes(c.zipCode)),
        "ZIP_MISMATCH"
    );

    // ───────────── GLOBAL PROCESSOR WHITELIST ─────────────
    bool validProcessor =
        keccak256(bytes(processor)) == keccak256(bytes("PAYPAL")) ||
        keccak256(bytes(processor)) == keccak256(bytes("STRIPE")) ||
        keccak256(bytes(processor)) == keccak256(bytes("APPLEPAY")) ||
        keccak256(bytes(processor)) == keccak256(bytes("GOOGLEPAY")) ||
        keccak256(bytes(processor)) == keccak256(bytes("INSTAGRAMPAY")) ||
        keccak256(bytes(processor)) == keccak256(bytes("REVOLUT")) ||
        keccak256(bytes(processor)) == keccak256(bytes("BINANCE")) ||
        keccak256(bytes(processor)) == keccak256(bytes("PAYONEER")) ||
        keccak256(bytes(processor)) == keccak256(bytes("FACEBOOKPAY")) ||
        keccak256(bytes(processor)) == keccak256(bytes("NETFLIXPAY")) ||
        keccak256(bytes(processor)) == keccak256(bytes("JAPANPROC")) ||
        keccak256(bytes(processor)) == keccak256(bytes("CHINAPROC"));

    require(validProcessor, "PROC");

    // ───────────── CARD-SPECIFIC PROCESSOR CHECK (NEW) ─────────────
    bytes32 p = keccak256(bytes(processor));
    require(cardProcessorAllowed[cardIndex][p], "PROC_NOT_ALLOWED");

    // ───────────── BROADCAST SYSTEM ─────────────
    uint256 id = broadcast(
        keccak256("VALIDATE_ZIP"),
        abi.encode(
            msg.sender,
            cardIndex,
            zip,
            processor,
            true,
            block.timestamp
        )
    );
    _executeBroadcast(id);

    return true;
}

    function isProcessorCompatible(uint idx, string calldata processor) external view returns (bool) {
    require(idx < cards.length, "Invalid card index");
    PaymentCard memory c = cards[idx];

    bytes32 procHash = keccak256(bytes(processor));
    bytes32 amexHash = keccak256(bytes("American Express"));

    // List of supported processors
    bool validProcessor = 
        procHash == keccak256(bytes("PAYPAL")) ||
        procHash == keccak256(bytes("STRIPE")) ||
        procHash == keccak256(bytes("APPLEPAY")) ||
        procHash == keccak256(bytes("GOOGLEPAY")) ||
        procHash == keccak256(bytes("INSTAGRAMPAY")) ||
        procHash == keccak256(bytes("REVOLUT")) ||
        procHash == keccak256(bytes("BINANCE")) ||
        procHash == keccak256(bytes("PAYONEER")) ||
        procHash == keccak256(bytes("FACEBOOKPAY")) ||
        procHash == keccak256(bytes("NETFLIXPAY")) ||
        procHash == keccak256(bytes("JAPANPROC")) ||
        procHash == keccak256(bytes("CHINAPROC"));

    if (!validProcessor) return false;

    // ───── Processor-specific rules ─────
    if (procHash == keccak256(bytes("STRIPE")) || procHash == keccak256(bytes("APPLEPAY")) || procHash == keccak256(bytes("GOOGLEPAY"))) {
        // CVV length rules
        if (keccak256(bytes(c.cardType)) == amexHash) {
            if (bytes(c.cvv2).length != 4) return false;
        } else {
            if (bytes(c.cvv2).length != 3) return false;
        }
        return true;
    }

    if (procHash == keccak256(bytes("PAYPAL")) || procHash == keccak256(bytes("REVOLUT")) || procHash == keccak256(bytes("PAYONEER"))) {
        // US-only cards with 5-digit ZIP
        if (keccak256(bytes(c.country)) != keccak256("United States")) return false;
        if (bytes(c.zipCode).length != 5) return false;
        return true;
    }

    if (procHash == keccak256(bytes("BINANCE")) || procHash == keccak256(bytes("FACEBOOKPAY")) || procHash == keccak256(bytes("NETFLIXPAY"))) {
        // Require active card and valid CVV (3 or 4)
        if (keccak256(bytes(c.status)) != keccak256("ACTIVE")) return false;
        if (bytes(c.cvv2).length < 3) return false;
        return true;
    }

    if (procHash == keccak256(bytes("JAPANPROC"))) {
        // Only Japanese cards (example)
        if (keccak256(bytes(c.country)) != keccak256("Japan")) return false;
        return true;
    }

    if (procHash == keccak256(bytes("CHINAPROC"))) {
        // Only China UnionPay cards
        if (keccak256(bytes(c.country)) != keccak256("China")) return false;
        return true;
    }

    return false; // default fallback
}

    function _binMetadata(string memory cardType)
    internal
    pure
    returns (string memory issuer, string memory binRange)
{
    bytes32 h = keccak256(bytes(cardType));

    if (h == keccak256("Visa")) return ("Visa Inc", "4000-4999");
    if (h == keccak256("MasterCard")) return ("MasterCard Inc", "5100-5599");
    if (h == keccak256("American Express")) return ("American Express", "3400-3799");
    if (h == keccak256("Discover")) return ("Discover Network", "6011");
    if (h == keccak256("JCB")) return ("JCB Co., Ltd.", "3528-3589");
    if (h == keccak256("China UnionPay")) return ("China UnionPay", "6200-6299");

    return ("Unknown", "N/A");
}

    function _randRange(uint seed, uint min, uint max) internal pure returns (string memory) {
    uint r = uint(keccak256(abi.encodePacked(seed))) % (max - min);
    return _uintToString(min + r);
}


    function _numericString(uint seed, uint len) internal pure returns (string memory) {
    bytes memory b = new bytes(len);
    uint r = uint(keccak256(abi.encodePacked(seed)));
    for (uint i = 0; i < len; i++) {
        b[i] = bytes1(uint8(48 + (r % 10)));
        r /= 10;
    }
    return string(b);
}



    function _luhnCheckDigitString(string memory noCheck) internal pure returns (string memory) {
    bytes memory digits = bytes(noCheck);
    uint sum = 0;
    bool dbl = true;

    for (uint i = digits.length; i > 0; --i) {
        uint8 d = uint8(digits[i - 1]) - 48;
        if (dbl) {
            uint dd = uint(d) * 2;
            if (dd > 9) dd -= 9;
            sum += dd;
        } else {
            sum += d;
        }
        dbl = !dbl;
    }

    uint check = (10 - (sum % 10)) % 10;
    return _uintToString(check);
}

    function _uintToString(uint v) internal pure returns (string memory) {
    if (v == 0) return "0";

    uint temp = v;
    uint len;

    while (temp != 0) {
        len++;
        temp /= 10;
    }

    bytes memory b = new bytes(len);
    uint k = len;
    temp = v;

    while (temp != 0) {
        k--;
        b[k] = bytes1(uint8(48 + temp % 10));
        temp /= 10;
    }

    return string(b);
}

    function _generateExpiration(uint seed) internal pure returns (string memory, uint32) {
    uint month = 1 + (uint(keccak256(abi.encodePacked(seed, "m"))) % 12);
    uint year = 26 + (uint(keccak256(abi.encodePacked(seed, "y"))) % 9);
    
    string memory mm = month < 10 ? string(abi.encodePacked("0", _uintToString(month))) : _uintToString(month);
    uint32 ts = uint32((year + 2000 - 1970) * 365 days + month * 30 days);
    string memory exp = string(abi.encodePacked(mm, "/", _uintToString(year)));
    
    return (exp, ts);
}

    function _isActive(PaymentCard storage c) internal view returns (bool) {
    return keccak256(bytes(c.status)) == keccak256(bytes("ACTIVE"));
}


    receive() external payable {
        uint256 id = broadcast(keccak256("RECEIVE_ETH"), abi.encode(msg.sender,msg.value,address(this).balance));
        _executeBroadcast(id);
        emit ContractETHDeposited(msg.sender,msg.value,address(this).balance);
    }
}


