import {test,expect} from "bun:test"
import {advance} from "./Spring"

test("at 30, 60 and 120 Hz the same spring travels the same distance",()=>{
  const expected=advance(0,0,1,.3)
  expect(expected.x).toBeGreaterThan(.94)
  expect(expected.x).toBeLessThan(.96)
  for(const hz of [30,60,120]){
    let state={x:0,v:0}
    for(let frame=0;frame<hz*.3;frame++){
      state=advance(state.x,state.v,1,1/hz)
    }
    expect(state.x).toBeCloseTo(expected.x,10)
    expect(state.v).toBeCloseTo(expected.v,10)
  }
})

test("a reversal preserves velocity before coming to rest",()=>{
  const a=advance(0,0,1,.08)
  const b=advance(a.x,a.v,0,0)
  expect(b.x).toBe(a.x)
  expect(b.v).toBe(a.v)
  expect(advance(b.x,b.v,0,.005).x).toBeGreaterThan(b.x)
  expect(advance(b.x,b.v,0,1).x).toBeCloseTo(0,4)
})