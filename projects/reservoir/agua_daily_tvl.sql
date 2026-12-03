-- AGUA GLOBAL CARRY: DAILY TVL FROM INCEPTION (Ethereum + Monad)
--
-- TVL(day) = shares outstanding on both chains x share price, at the end of each UTC day.
--   Shares:  mints minus burns of the vault token itself (it is the share token and a LayerZero OFT,
--            so bridging burns on one chain and mints on the other: no double count).
--   Price:   Agua pays a fixed per-second rate, so the price is rebuilt from the RateUpdated events,
--            then scaled to the real price paid at each Ethereum deposit (USDC in / shares minted).
--   Why not totalAssets / USDC balance: totalAssets is never called on-chain (empty call table), and the
--            vault's USDC balance is ~$0 because the allocator moves deposits out straight away.
--
-- Only two fixed inputs, both facts about the contracts (search/replace if they ever change):
--   Agua vault Ethereum  0xa98b4a70e17e55045cde4972b95bc2e8cec22a0f
--   Agua vault Monad     0x2abc42250154752273a4560e875c858623f83ecc
--   USDC Ethereum (Circle) 0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48, used only to price deposits
--
-- Check it against: 26 Nov 2026 app -> Ethereum ~$10.91M, Monad ~$9.17M, total ~$20.08M
--                   13 Sep 2026 app -> total ~$12.10M
--                   price_check_* columns: model price vs real deposit prices (should be ~0%).
--                   They are one number for the whole history, repeated on every row.

with share_moves as (            -- every mint (+) and burn (-) of Agua shares, both chains
    select 'ethereum' as chain, evt_block_time as t, evt_tx_hash as tx,
           case when "from" = 0x0000000000000000000000000000000000000000
                then cast(value as double) else -cast(value as double) end / 1e18 as shares
    from erc20_ethereum.evt_transfer
    where contract_address = 0xa98b4a70e17e55045cde4972b95bc2e8cec22a0f
      and ("from" = 0x0000000000000000000000000000000000000000
           or "to" = 0x0000000000000000000000000000000000000000)
    union all
    select 'monad', evt_block_time, evt_tx_hash,
           case when "from" = 0x0000000000000000000000000000000000000000
                then cast(value as double) else -cast(value as double) end / 1e18
    from erc20_monad.evt_transfer
    where contract_address = 0x2abc42250154752273a4560e875c858623f83ecc
      and ("from" = 0x0000000000000000000000000000000000000000
           or "to" = 0x0000000000000000000000000000000000000000)
),
inception as (select min(t) as t0 from share_moves),

rate_events as (                 -- every RateUpdated(oldRate, newRate, timestamp) the admin emitted.
    -- Read from raw logs, so it works on any Dune account (no dependency on Reservoir's decoded tables).
    -- topic0 = keccak of the event signature; data = 3 words: oldRate | newRate | timestamp
    select block_time as t,
           cast(bytearray_to_uint256(bytearray_substring(data,  1, 32)) as double) as old_rate,
           cast(bytearray_to_uint256(bytearray_substring(data, 33, 32)) as double) as new_rate
    from ethereum.logs
    where contract_address = 0xa98b4a70e17e55045cde4972b95bc2e8cec22a0f
      and topic0 = 0xa387c3601f61e88a17e341cfebf7ab826a8cd4544cd72b2dc0cf12988e77754b
),
rate_points as (                 -- the rate that applied before the first change (from the start of time),
    select timestamp '1970-01-01 00:00:00' as t,   -- then each new rate from the moment it was set.
           (select min_by(old_rate, t) from rate_events) as rate   -- (fix: this used to start at inception,
    union all                                                      --  which broke when the first deposit
    select t, new_rate from rate_events                            --  came after the first rate change)
),
segments as (                    -- r = per-second growth rate (contract stores it x 1e27)
    select t as seg_start,
           coalesce(lead(t) over (order by t), timestamp '2100-01-01 00:00:00') as seg_end,
           rate / 1e27 as r
    from rate_points
),

days as (
    select d, least(d + interval '1' day, now()) as snap
    from unnest(sequence(cast(date_trunc('day', (select t0 from inception)) as timestamp),
                         cast(date_trunc('day', now()) as timestamp), interval '1' day)) as x(d)
),
day_growth as (                  -- L = log growth since inception, up to each day's snapshot
    select dy.d, dy.snap,
           sum(s.r * greatest(0, to_unixtime(least(dy.snap, s.seg_end))
                                 - to_unixtime(greatest(s.seg_start, (select t0 from inception))))) as L,
           max_by(s.r, s.seg_start) as r_now
    from days dy cross join segments s
    where s.seg_start < dy.snap
    group by 1, 2
),

deposits as (                    -- real prices: USDC that entered the vault / shares minted, same tx
    select m.t, u.usdc / m.shares as px_paid
    from (select evt_tx_hash, min(evt_block_time) as t, sum(cast(value as double)) / 1e18 as shares
          from erc20_ethereum.evt_transfer
          where contract_address = 0xa98b4a70e17e55045cde4972b95bc2e8cec22a0f
            and "from" = 0x0000000000000000000000000000000000000000
          group by 1) m
    join (select evt_tx_hash, sum(cast(value as double)) / 1e6 as usdc
          from erc20_ethereum.evt_transfer
          where contract_address = 0xa0b86991c6218b36c1d19d4a2e9eb0ce3606eb48
            and "to" = 0xa98b4a70e17e55045cde4972b95bc2e8cec22a0f
            and evt_block_date >= (select cast(t0 as date) from inception)
          group by 1) u on u.evt_tx_hash = m.evt_tx_hash
    where m.shares > 0
),
deposit_growth as (
    select dp.t, dp.px_paid,
           sum(s.r * greatest(0, to_unixtime(least(dp.t, s.seg_end))
                                 - to_unixtime(greatest(s.seg_start, (select t0 from inception))))) as L
    from deposits dp cross join segments s
    where s.seg_start < dp.t
    group by 1, 2
),
base as (                        -- price at inception that best fits every real deposit
    select approx_percentile(px_paid / exp(L), 0.5) as p0, count(*) as n_deposits from deposit_growth
),
fit as (
    select approx_percentile(abs(dg.px_paid / (b.p0 * exp(dg.L)) - 1), 0.5) as median_err,
           max(abs(dg.px_paid / (b.p0 * exp(dg.L)) - 1)) as max_err
    from deposit_growth dg cross join base b
),

supply as (                      -- shares outstanding at each day's snapshot
    select dy.d,
           coalesce(sum(case when m.chain = 'ethereum' then m.shares end), 0) as shares_eth,
           coalesce(sum(case when m.chain = 'monad'    then m.shares end), 0) as shares_monad
    from days dy join share_moves m on m.t < dy.snap
    group by 1
)

select g.d                                              as day,
       b.p0 * exp(g.L)                                  as share_price,
       (power(1 + g.r_now, 31536000) - 1) * 100         as apy_pct,   -- per-second compounding, as the contract does
       s.shares_eth   * b.p0 * exp(g.L)                 as tvl_ethereum,
       s.shares_monad * b.p0 * exp(g.L)                 as tvl_monad,
       (s.shares_eth + s.shares_monad) * b.p0 * exp(g.L) as tvl_total,
       (s.shares_eth + s.shares_monad) * b.p0 * exp(g.L)
         - lag((s.shares_eth + s.shares_monad) * b.p0 * exp(g.L)) over (order by g.d) as tvl_change_1d,
       f.median_err                                     as price_check_median_err,
       f.max_err                                        as price_check_max_err,
       b.n_deposits                                     as price_check_deposits
from day_growth g
join supply s on s.d = g.d
cross join base b
cross join fit f
order by day desc
