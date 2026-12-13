-- ALPHA AGUA 03 · Who posted Agua shares into lending venues (Morpho, Curvance, ...)?
-- For every CONTRACT that holds Agua shares, the wallets that sent shares into it, net of what
-- came back out. Answers: is the Morpho / Curvance side of Agua TVL outside users looping, or
-- Reservoir-related wallets recycling the same capital?
-- Run 02 first: the venues are the contract rows there.

with t as (
  select 'ethereum' as chain, "from" as src, "to" as dst, cast(value as double) / 1e18 as shares, evt_block_time as ts
  from erc20_ethereum.evt_transfer where contract_address = 0xa98b4a70e17e55045cde4972b95bc2e8cec22a0f
  union all
  select 'monad', "from", "to", cast(value as double) / 1e18, evt_block_time
  from erc20_monad.evt_transfer where contract_address = 0x2abc42250154752273a4560e875c858623f83ecc
),

venues as (  -- every address that is a contract and has ever received Agua shares
  select distinct t.chain, t.dst as venue
  from t
  join (select 'ethereum' as chain, address from ethereum.creation_traces
        where address in (select dst from t where chain = 'ethereum')
        union all
        select 'monad', address from monad.creation_traces
        where address in (select dst from t where chain = 'monad')) c
    on c.chain = t.chain and c.address = t.dst
  where t.dst <> 0x0000000000000000000000000000000000000000
),

flows as (
  select t.chain, t.dst as venue, t.src as counterparty, t.shares as net, t.ts
  from t join venues v on v.chain = t.chain and v.venue = t.dst
  union all
  select t.chain, t.src, t.dst, -t.shares, t.ts
  from t join venues v on v.chain = t.chain and v.venue = t.src
)

select chain,
       venue,
       counterparty,
       case
         when counterparty = 0x3063C5907FAa10c01B242181Aa689bEb23D2BD65 then 'Reservoir liquidity wallet'
         when counterparty = 0x086eb9C2B14dD657ae77D07dF9115A2F946CE327 then 'Agua allocator'
         when counterparty = 0x0000000000000000000000000000000000000000 then 'mint/burn'
         else ''
       end                         as known_as,
       round(sum(net), 2)          as net_shares_in_venue,
       count(*)                    as transfers,
       min(ts)                     as first_move,
       max(ts)                     as last_move
from flows
where counterparty <> venue
group by 1, 2, 3, 4
having abs(sum(net)) > 1
order by abs(sum(net)) desc
