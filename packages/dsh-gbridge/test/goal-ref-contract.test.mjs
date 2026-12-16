import { GatewayAdapter } from '../lib/gateway.js';
import test from 'node:test';
import assert from 'node:assert/strict';
import { Readable } from 'node:stream';
import { registerChatAndInteractionsDomain } from '../lib/domains/chat.js';
const current = {id:'replacement-B',revision:3};
const previous = {id:'previous-A',revision:1};
const peer = Object.freeze({name:'synthetic-only'});
function sample() {
  let post;
  const calls=[];
  const router={get(){},put(){},patch(){},delete(){},post(path,handle){if(path==='/sessions/:id/goals')post=handle;}};
  registerChatAndInteractionsDomain(router,{
    ctx:{},hub:{},normalizer:{},gateway:{
      has:(ep)=>ep==='goals/get',
      async call(ep,args,opt){
        assert.equal(opt.peer,peer);
        assert.equal(args.agentId,'isolated-session');
        calls.push([ep,args]);
        if (ep==='goals/get') return current;
        if (ep==='goals/create') return {ref:current};
        if (args.ref.id!==current.id || args.ref.revision!==current.revision) {
          throw Object.assign(new Error('synthetic stale revision'),{code:'GOAL_STALE_REVISION'});
        }
        return {ref:args.ref};
      }
    }
  });
  const invoke=async body=>{
    let status, payload;
    await post(Readable.from([Buffer.from(JSON.stringify(body))]),{
      writeHead(x){status=x;},end(x){payload=JSON.parse(x);}
    },{params:{id:'isolated-session'},peer});
    return {status,payload};
  };
  return {invoke,calls};
}
for (const action of ['edit','pause','resume','complete','clear']) {
  test(`${action} missing goal revision fails before any read or mutation`, async ()=>{
    const s=sample();
    await assert.rejects(s.invoke({action,goalId:previous.id}),e=>e.status===409);
    assert.deepEqual(s.calls,[]);
  });
  test(`${action} old ref goes to DSH once without retarget/retry`, async ()=>{
    const s=sample();
    await assert.rejects(s.invoke({action,ref:previous}),{code:'GOAL_STALE_REVISION'});
    assert.deepEqual(s.calls.map(([ep,req])=>[ep,req.ref]),[[`goals/${action}`,previous]]);
  });
  test(`${action} current ref succeeds once for the original target`, async ()=>{
    const s=sample();
    assert.equal((await s.invoke({action,ref:current,objective:'Synthetic only'})).status,200);
    assert.deepEqual(s.calls.map(([ep,req])=>[ep,req.ref]),[[`goals/${action}`,current]]);
  });
}
test('typed create requires no goal ref',async()=>{
  const s=sample();
  const r=await s.invoke({action:'create',objective:'Synthetic only'});
  assert.equal(r.status,200);
  assert.deepEqual(r.payload.result.ref,current);
});

test('malformed references and mismatched claims neither read nor write',async()=>{
  for (const payload of [
    {ref:{id:'',revision:1}},
    {ref:{id:123,revision:1}},
    {ref:{id:'replacement-B',revision:0}},
    {ref:{id:'replacement-B',revision:1.5}},
    {ref:{id:'replacement-B',revision:'1'}},
    {ref:{id:'replacement-B',revision:Number.MAX_SAFE_INTEGER+1}},
    {ref:current,goalId:'previous-A'},
  ]) {
    const s=sample();
    await assert.rejects(s.invoke({action:'pause',...payload}),e=>e.status===409);
    assert.deepEqual(s.calls,[]);
  }
});

test('official stale revision is an explicit terminal bridge conflict', async () => {
  const upstream = {
    claimsEndpoint: () => true,
    dispatchRpc: async () => ({ok:false,error:{code:'GOAL_STALE_REVISION',message:'stale',details:{revision:2}}}),
  };
  const gateway = new GatewayAdapter({get: key => key === 'typertGateway' ? upstream : null});
  await assert.rejects(gateway.call('goals/pause', {agentId:'isolated-session',ref:previous}),
    e => e.status === 409 && e.code === 'gbridge/goal_revision_conflict' &&
      e.retryable === false && e.details.upstreamCode === 'GOAL_STALE_REVISION' &&
      e.details.upstreamDetails.revision === 2);
});

test('RC3 opaque stale Goal is terminal, not retargeted, and does not leak IDs to the app message', async () => {
  for (const currentId of ['goal-synthetic-a', 'goal-synthetic-b']) {
    const ref = {id:'goal-synthetic-a', revision:1};
    const calls = [];
    const state = {id: currentId, revision: 2};
    const upstream = {claimsEndpoint:()=>true, dispatchRpc:async (...args)=>{
      calls.push(args);
      return {ok:false,error:{code:'gateway/internal',message:
        `stale goal ref "${ref.id}" revision 1; current is "${state.id}" revision 2`,
        details:{id:state.id, nested:{goalText:"synthetic private text"}}}};
    }};
    const g = new GatewayAdapter({get:key=>key==='typertGateway'?upstream:null});
    await assert.rejects(g.call('goals/pause',{agentId:'isolated-session', ref}), e=>
      e.status===409 && !e.retryable && e.code==='gbridge/goal_revision_conflict' &&
      e.details.upstreamCode==='gateway/internal' && !e.message.includes('goal-synthetic') &&
      !Object.hasOwn(e.details, 'upstreamDetails'));
    assert.equal(calls.length,1);
    assert.deepEqual(state,{id:currentId,revision:2});
  }
});

test('unknown internal errors or non-mutation endpoints retain existing upstream status', async () => {
  const exact = 'stale goal ref "goal-a" revision 1; current is "goal-a" revision 2';
  for (const [endpoint, message] of [['goals/pause', exact + ' (unrelated)'],
      ['goals/get', exact], ['goals/pause','transport failure']]) {
    const upstream = {claimsEndpoint:()=>true,dispatchRpc:async()=>({
      ok:false,error:{code:'gateway/internal',message,details:{existing:true}},
    })};
    const g = new GatewayAdapter({get:key=>key==='typertGateway'?upstream:null});
    await assert.rejects(g.call(endpoint,{}),e=>e.status===502 && e.retryable===true &&
      e.details.upstreamDetails.existing===true);
  }
});

test('exact RC3 empty current Goal is terminal only for an original referenced mutation', async () => {
  for (const [endpoint, args, code, message, matches] of [
    ...['edit', 'pause', 'resume', 'complete', 'clear'].map(action =>
      [`goals/${action}`, {agentId:'isolated-session', ref:previous}, 'gateway/internal', 'no current goal', true]),
    ['goals/pause', {agentId:'isolated-session'}, 'gateway/internal', 'no current goal', false],
    ['goals/pause', {ref:{id:'goal-a', revision:0}}, 'gateway/internal', 'no current goal', false],
    ['goals/create', {ref:previous}, 'gateway/internal', 'no current goal', false],
    ['goals/get', {ref:previous}, 'gateway/internal', 'no current goal', false],
    ['goals/pause', {ref:previous}, 'gateway/internal', 'no current goal\n', false],
    ['goals/pause', {ref:previous}, 'gateway/internal', 'agent is not live', false],
    ['goals/pause', {ref:previous}, 'lookup/not-found', 'no current goal', false],
  ]) {
    const calls = [];
    const error = {code, message, details:{privateText:'synthetic internal detail'}};
    const upstream = {claimsEndpoint:()=>true,dispatchRpc:async (ep, payload)=>{
      calls.push([ep,payload]);
      return {ok:false,error};
    }};
    const g = new GatewayAdapter({get:key=>key==='typertGateway'?upstream:null});
    await assert.rejects(g.call(endpoint,args), e=>matches
      ? e.status===409 && !e.retryable && e.code==='gbridge/goal_no_current' &&
        e.message==='当前没有目标。' && !Object.hasOwn(e.details,'upstreamDetails')
      : e.status===(code==='lookup/not-found'?404:502) &&
        e.details.upstreamDetails.privateText==='synthetic internal detail');
    assert.deepEqual(calls, [[endpoint,{args}]]);
  }
});
