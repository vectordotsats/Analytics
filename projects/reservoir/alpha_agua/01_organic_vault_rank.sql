-- ALPHA AGUA 01 · Which USDC vaults have real, organic deposit activity?
-- Every ERC-4626 vault on Ethereum, Base and Monad that took USDC deposits in the last 30 days,
-- ranked by how many different wallets deposited. Nothing is listed by hand: a vault shows up
-- because it emitted the standard Deposit event and USDC actually moved into it in the same tx.
--
-- ERC-4626 Deposit(address indexed sender, address indexed owner, uint256 assets, uint256 shares)
--   topic0 = 0xdcbc1c05240f31ff3ad067ef1ee35ce4997762752e3a095284754544f4c709d7
--   sender = who called deposit (a router, an app, or the user) -> tells us the DISTRIBUTION CHANNEL
--   owner  = who gets the shares (the depositor)
-- ERC-4626 Withdraw(sender, receiver, owner, assets, shares)
--   topic0 = 0xfbde797d201c681b91056529119e0b02407c7bb96a4a2c75c01fc9667232c8db
--
-- Known blind spots: vaults that don't emit standard Deposit (Agua emits its own events -> see 02),
-- and vaults where USDC goes somewhere other than the vault address (e.g. straight to a PSM).

with usdc as (  -- canonical USDC per chain (Circle's contracts; an identity, not a data choice)
  select 'ethereum' as chain, 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48 as token
  union all select 'base', 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913
  union all select 'monad', 0x754704bc059f8c67012fed69bc8a327a5aafb603   -- the USDC Agua's Monad vault holds
),

dep_logs as (
  select 'ethereum' as chain, contract_address as vault, tx_hash, block_time,
         bytearray_substring(topic1, 13, 20) as sender,
         bytearray_substring(topic2, 13, 20) as owner,
         bytearray_to_uint256(bytearray_substring(data, 1, 32)) as assets
  from ethereum.logs
  where topic0 = 0xdcbc1c05240f31ff3ad067ef1ee35ce4997762752e3a095284754544f4c709d7
    and block_date >= current_date - interval '30' day
  union all
  select 'base', contract_address, tx_hash, block_time,
         bytearray_substring(topic1, 13, 20), bytearray_substring(topic2, 13, 20),
         bytearray_to_uint256(bytearray_substring(data, 1, 32))
  from base.logs
  where topic0 = 0xdcbc1c05240f31ff3ad067ef1ee35ce4997762752e3a095284754544f4c709d7
    and block_date >= current_date - interval '30' day
  union all
  select 'monad', contract_address, tx_hash, block_time,
         bytearray_substring(topic1, 13, 20), bytearray_substring(topic2, 13, 20),
         bytearray_to_uint256(bytearray_substring(data, 1, 32))
  from monad.logs
  where topic0 = 0xdcbc1c05240f31ff3ad067ef1ee35ce4997762752e3a095284754544f4c709d7
    and block_date >= current_date - interval '30' day
),

usdc_in as (  -- USDC that landed on a vault address in a tx that also emitted Deposit
  select 'ethereum' as chain, evt_tx_hash as tx_hash, "to" as vault, value
  from erc20_ethereum.evt_transfer
  where contract_address = (select token from usdc where chain = 'ethereum')
    and evt_block_date >= current_date - interval '30' day
    and evt_tx_hash in (select tx_hash from dep_logs where chain = 'ethereum')
  union all
  select 'base', evt_tx_hash, "to", value
  from erc20_base.evt_transfer
  where contract_address = (select token from usdc where chain = 'base')
    and evt_block_date >= current_date - interval '30' day
    and evt_tx_hash in (select tx_hash from dep_logs where chain = 'base')
  union all
  select 'monad', evt_tx_hash, "to", value
  from erc20_monad.evt_transfer
  where contract_address in (select token from usdc where chain = 'monad')
    and evt_block_date >= current_date - interval '30' day
    and evt_tx_hash in (select tx_hash from dep_logs where chain = 'monad')
),

deposits as (  -- one row per real USDC deposit
  select distinct d.chain, d.vault, d.tx_hash, d.block_time, d.sender, d.owner,
         cast(d.assets as double) / 1e6 as usd
  from dep_logs d
  join usdc_in u
    on u.chain = d.chain and u.tx_hash = d.tx_hash and u.vault = d.vault and u.value = d.assets
),

withdrawals as (
  select 'ethereum' as chain, contract_address as vault,
         bytearray_substring(topic3, 13, 20) as owner,
         cast(bytearray_to_uint256(bytearray_substring(data, 1, 32)) as double) / 1e6 as usd
  from ethereum.logs
  where topic0 = 0xfbde797d201c681b91056529119e0b02407c7bb96a4a2c75c01fc9667232c8db
    and block_date >= current_date - interval '30' day
    and contract_address in (select vault from deposits where chain = 'ethereum')
  union all
  select 'base', contract_address, bytearray_substring(topic3, 13, 20),
         cast(bytearray_to_uint256(bytearray_substring(data, 1, 32)) as double) / 1e6
  from base.logs
  where topic0 = 0xfbde797d201c681b91056529119e0b02407c7bb96a4a2c75c01fc9667232c8db
    and block_date >= current_date - interval '30' day
    and contract_address in (select vault from deposits where chain = 'base')
  union all
  select 'monad', contract_address, bytearray_substring(topic3, 13, 20),
         cast(bytearray_to_uint256(bytearray_substring(data, 1, 32)) as double) / 1e6
  from monad.logs
  where topic0 = 0xfbde797d201c681b91056529119e0b02407c7bb96a4a2c75c01fc9667232c8db
    and block_date >= current_date - interval '30' day
    and contract_address in (select vault from deposits where chain = 'monad')
),

contracts as (  -- depositors that are contracts (smart wallets, routers, other vaults)
  select 'ethereum' as chain, address from ethereum.creation_traces
  where address in (select owner from deposits where chain = 'ethereum')
  union all
  select 'base', address from base.creation_traces
  where address in (select owner from deposits where chain = 'base')
  union all
  select 'monad', address from monad.creation_traces
  where address in (select owner from deposits where chain = 'monad')
),

per_owner as (
  select chain, vault, owner, count(*) as n, sum(usd) as usd
  from deposits group by 1, 2, 3
),

owner_stats as (
  select chain, vault, count_if(n >= 2) as repeat_depositors, max(usd) as top_owner_usd
  from per_owner group by 1, 2
),

per_sender as (  -- the main door deposits came through
  select chain, vault, sender, count(*) as n,
         row_number() over (partition by chain, vault order by count(*) desc) as rk
  from deposits group by 1, 2, 3
),

summary as (
  select d.chain, d.vault,
         count(*)                                   as deposits,
         count(distinct d.owner)                    as depositors,
         sum(d.usd)                                 as usd_in,
         approx_percentile(d.usd, 0.5)              as median_deposit_usd,
         count_if(d.usd < 1e3)                      as dep_under_1k,
         count_if(d.usd >= 1e3 and d.usd < 1e4)     as dep_1k_10k,
         count_if(d.usd >= 1e4 and d.usd < 1e5)     as dep_10k_100k,
         count_if(d.usd >= 1e5 and d.usd < 1e6)     as dep_100k_1m,
         count_if(d.usd >= 1e6)                     as dep_1m_plus,
         sum(case when d.usd >= 1e6 then d.usd else 0 end) / sum(d.usd) as share_of_usd_from_1m_plus,
         count(distinct case when c.address is not null then d.owner end) * 1.0
           / count(distinct d.owner)                as share_depositors_contracts
  from deposits d
  left join contracts c on c.chain = d.chain and c.address = d.owner
  group by 1, 2
)

select s.chain,
       s.vault,
       t.symbol,
       s.depositors,
       s.deposits,
       o.repeat_depositors,
       round(s.usd_in)                                  as usd_in_30d,
       round(coalesce(w.usd_out, 0))                    as usd_out_30d,
       round(s.usd_in - coalesce(w.usd_out, 0))         as net_flow_30d,
       round(s.median_deposit_usd, 2)                   as median_deposit_usd,
       s.dep_under_1k, s.dep_1k_10k, s.dep_10k_100k, s.dep_100k_1m, s.dep_1m_plus,
       round(s.share_of_usd_from_1m_plus, 3)            as share_usd_from_1m_plus,
       round(o.top_owner_usd / s.usd_in, 3)            as top_depositor_share,
       round(s.share_depositors_contracts, 3)           as share_depositors_contracts,
       ps.sender                                        as main_entry_sender,
       round(ps.n * 1.0 / s.deposits, 3)                as main_entry_share
from summary s
join owner_stats o on o.chain = s.chain and o.vault = s.vault
left join (select chain, vault, sum(usd) as usd_out from withdrawals group by 1, 2) w
  on w.chain = s.chain and w.vault = s.vault
left join per_sender ps on ps.chain = s.chain and ps.vault = s.vault and ps.rk = 1
left join tokens.erc20 t on t.blockchain = s.chain and t.contract_address = s.vault
where s.depositors >= 5 and s.usd_in >= 100000
order by s.depositors desc
limit 100
