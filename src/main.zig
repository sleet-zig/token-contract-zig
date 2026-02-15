//! Fungible Token Contract (NEP-141)
//!
//! A minimal fungible token implementation following the NEP-141 standard.
//! https://nomicon.io/Standards/Tokens/FungibleToken/Core
//!
//! ## Features
//!
//! - ft_transfer: Transfer tokens between accounts
//! - ft_balance_of: Get account balance
//! - ft_total_supply: Get total token supply
//! - ft_metadata: Get token metadata (NEP-148)
//!
//! ## Deployment
//!
//! ```bash
//! # Build
//! zig build wasm -Doptimize=ReleaseSmall
//!
//! # Deploy
//! near deploy --accountId token.testnet --wasmFile zig-out/lib/contract.wasm
//!
//! # Initialize
//! near call token.testnet new '{"owner_id": "owner.testnet", "total_supply": "1000000000000000000000000"}' --accountId token.testnet
//! ```
//!
//! ## Usage
//!
//! ```bash
//! # Transfer tokens
//! near call token.testnet ft_transfer '{"receiver_id": "bob.testnet", "amount": "1000000000000000000"}' --accountId alice.testnet --depositYocto 1
//!
//! # Check balance
//! near view token.testnet ft_balance_of '{"account_id": "alice.testnet"}'
//!
//! # Get total supply
//! near view token.testnet ft_total_supply '{}'
//! ```

const std = @import("std");
const near = @import("near_sdk_zig");

const env = near.env;
const NearToken = near.NearToken;

// ============================================================================
// Constants
// ============================================================================

const STORAGE_PREFIX_BALANCES = "b:";
const STORAGE_KEY_TOTAL_SUPPLY = "total_supply";
const STORAGE_KEY_OWNER = "owner";

// Token metadata
const TOKEN_NAME = "Example Token";
const TOKEN_SYMBOL = "EXT";
const TOKEN_DECIMALS: u8 = 18;

// ============================================================================
// Allocator for WASM
// ============================================================================

var static_buf: [8192]u8 = undefined;
var fba = std.heap.FixedBufferAllocator.init(&static_buf);

fn getAllocator() std.mem.Allocator {
    return fba.allocator();
}

// ============================================================================
// Storage Helpers
// ============================================================================

fn getBalance(account_id: []const u8) u128 {
    const allocator = getAllocator();

    var key_buf: [128]u8 = undefined;
    const key = std.fmt.bufPrint(&key_buf, "{s}{s}", .{ STORAGE_PREFIX_BALANCES, account_id }) catch return 0;

    if (env.storageRead(allocator, key)) |data| {
        if (data.len >= 16) {
            return std.mem.readInt(u128, data[0..16], .little);
        }
    }
    return 0;
}

fn setBalance(account_id: []const u8, amount: u128) void {
    var key_buf: [128]u8 = undefined;
    const key = std.fmt.bufPrint(&key_buf, "{s}{s}", .{ STORAGE_PREFIX_BALANCES, account_id }) catch return;

    var value_buf: [16]u8 = undefined;
    std.mem.writeInt(u128, &value_buf, amount, .little);
    _ = env.storageWrite(key, &value_buf);
}

fn getTotalSupply() u128 {
    const allocator = getAllocator();

    if (env.storageRead(allocator, STORAGE_KEY_TOTAL_SUPPLY)) |data| {
        if (data.len >= 16) {
            return std.mem.readInt(u128, data[0..16], .little);
        }
    }
    return 0;
}

fn setTotalSupply(amount: u128) void {
    var value_buf: [16]u8 = undefined;
    std.mem.writeInt(u128, &value_buf, amount, .little);
    _ = env.storageWrite(STORAGE_KEY_TOTAL_SUPPLY, &value_buf);
}

fn setOwner(owner_id: []const u8) void {
    _ = env.storageWrite(STORAGE_KEY_OWNER, owner_id);
}

// ============================================================================
// Input Parsing
// ============================================================================

fn parseString(input: []const u8, key: []const u8) ?[]const u8 {
    // Find "key": "value"
    var search_buf: [64]u8 = undefined;
    const search = std.fmt.bufPrint(&search_buf, "\"{s}\":", .{key}) catch return null;

    const start_idx = std.mem.indexOf(u8, input, search) orelse return null;
    var idx = start_idx + search.len;

    // Skip whitespace
    while (idx < input.len and (input[idx] == ' ' or input[idx] == '\t')) : (idx += 1) {}

    if (idx >= input.len or input[idx] != '"') return null;
    idx += 1;

    // Find closing quote
    const value_start = idx;
    while (idx < input.len and input[idx] != '"') : (idx += 1) {}

    return input[value_start..idx];
}

fn parseU128(input: []const u8, key: []const u8) ?u128 {
    const str = parseString(input, key) orelse return null;
    return std.fmt.parseInt(u128, str, 10) catch null;
}

// ============================================================================
// Core FT Methods (NEP-141)
// ============================================================================

/// Transfer tokens to a receiver.
fn internalTransfer(sender_id: []const u8, receiver_id: []const u8, amount: u128, memo: ?[]const u8) bool {
    // Validate
    if (amount == 0) {
        env.panicStr("Amount must be greater than 0");
        return false;
    }

    if (std.mem.eql(u8, sender_id, receiver_id)) {
        env.panicStr("Sender and receiver must be different");
        return false;
    }

    // Check sender balance
    const sender_balance = getBalance(sender_id);
    if (sender_balance < amount) {
        env.panicStr("Insufficient balance");
        return false;
    }

    // Update balances
    setBalance(sender_id, sender_balance - amount);
    setBalance(receiver_id, getBalance(receiver_id) + amount);

    // Log transfer event
    if (memo) |m| {
        var log_buf: [256]u8 = undefined;
        const log_msg = std.fmt.bufPrint(&log_buf, "Transfer {d} from {s} to {s}: {s}", .{ amount, sender_id, receiver_id, m }) catch "Transfer";
        env.log(log_msg);
    } else {
        var log_buf: [256]u8 = undefined;
        const log_msg = std.fmt.bufPrint(&log_buf, "Transfer {d} from {s} to {s}", .{ amount, sender_id, receiver_id }) catch "Transfer";
        env.log(log_msg);
    }

    return true;
}

// ============================================================================
// Exported Contract Methods
// ============================================================================

/// Initialize the token contract.
/// Input: {"owner_id": "owner.near", "total_supply": "1000000"}
export fn new() void {
    if (env.storageHasKey(STORAGE_KEY_OWNER)) {
        env.panicStr("Contract already initialized");
        return;
    }

    const allocator = getAllocator();
    defer fba.reset();

    const input = env.input(allocator) catch {
        env.panicStr("Missing input");
        return;
    };

    const owner_id = parseString(input, "owner_id") orelse {
        env.panicStr("Missing owner_id");
        return;
    };

    const total_supply = parseU128(input, "total_supply") orelse {
        env.panicStr("Missing or invalid total_supply");
        return;
    };

    // Set owner
    setOwner(owner_id);

    // Set total supply and give all tokens to owner
    setTotalSupply(total_supply);
    setBalance(owner_id, total_supply);

    env.log("Token initialized");
}

/// Transfer tokens to receiver.
/// Input: {"receiver_id": "bob.near", "amount": "1000", "memo": "optional"}
export fn ft_transfer() void {
    // Require 1 yoctoNEAR deposit for security
    const deposit = env.attachedDeposit();
    if (deposit.asYoctonear() < 1) {
        env.panicStr("Requires attached deposit of exactly 1 yoctoNEAR");
        return;
    }

    const allocator = getAllocator();
    defer fba.reset();

    const input = env.input(allocator) catch {
        env.panicStr("Missing input");
        return;
    };

    const receiver_id = parseString(input, "receiver_id") orelse {
        env.panicStr("Missing receiver_id");
        return;
    };

    const amount = parseU128(input, "amount") orelse {
        env.panicStr("Missing or invalid amount");
        return;
    };

    const memo = parseString(input, "memo");

    const sender_id = env.predecessorAccountId(allocator) catch {
        env.panicStr("Failed to get sender");
        return;
    };

    _ = internalTransfer(sender_id, receiver_id, amount, memo);
}

/// Get the balance of an account.
/// Input: {"account_id": "alice.near"}
export fn ft_balance_of() void {
    const allocator = getAllocator();
    defer fba.reset();

    const input = env.input(allocator) catch {
        env.valueReturn("\"0\"");
        return;
    };

    const account_id = parseString(input, "account_id") orelse {
        env.valueReturn("\"0\"");
        return;
    };

    const balance = getBalance(account_id);

    var buf: [64]u8 = undefined;
    const json = std.fmt.bufPrint(&buf, "\"{d}\"", .{balance}) catch "\"0\"";
    env.valueReturn(json);
}

/// Get the total token supply.
export fn ft_total_supply() void {
    const supply = getTotalSupply();

    var buf: [64]u8 = undefined;
    const json = std.fmt.bufPrint(&buf, "\"{d}\"", .{supply}) catch "\"0\"";
    env.valueReturn(json);
}

/// Get token metadata (NEP-148).
export fn ft_metadata() void {
    var buf: [512]u8 = undefined;
    const json = std.fmt.bufPrint(&buf,
        \\{{"spec":"ft-1.0.0","name":"{s}","symbol":"{s}","decimals":{d}}}
    , .{ TOKEN_NAME, TOKEN_SYMBOL, TOKEN_DECIMALS }) catch "{}";
    env.valueReturn(json);
}

// ============================================================================
// Tests
// ============================================================================

test "parseString" {
    const input = "{\"receiver_id\": \"bob.near\", \"amount\": \"1000\"}";

    const receiver = parseString(input, "receiver_id");
    try std.testing.expect(receiver != null);
    try std.testing.expectEqualStrings("bob.near", receiver.?);

    const amount = parseString(input, "amount");
    try std.testing.expect(amount != null);
    try std.testing.expectEqualStrings("1000", amount.?);

    const missing = parseString(input, "missing");
    try std.testing.expect(missing == null);
}

test "parseU128" {
    const input = "{\"amount\": \"1000000000000000000\"}";

    const amount = parseU128(input, "amount");
    try std.testing.expect(amount != null);
    try std.testing.expectEqual(@as(u128, 1000000000000000000), amount.?);
}

test "token constants" {
    try std.testing.expectEqualStrings("Example Token", TOKEN_NAME);
    try std.testing.expectEqualStrings("EXT", TOKEN_SYMBOL);
    try std.testing.expectEqual(@as(u8, 18), TOKEN_DECIMALS);
}
