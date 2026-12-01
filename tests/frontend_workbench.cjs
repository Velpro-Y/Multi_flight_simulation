const fs = require('fs'), vm = require('vm'), assert = require('assert');
const nodes = new Map();
function node(id) { if(!nodes.has(id)) nodes.set(id, {textContent:'',innerHTML:'',disabled:false,style:{},classList:{toggle(){},add(){},remove(){}},setAttribute(){},addEventListener(){}});return nodes.get(id); }
const document={getElementById:node,querySelector:node,querySelectorAll:()=>[],createElement:()=>node('escape')};
const sandbox={document,window:{scrollTo(){}},localStorage:{setItem(){},getItem(){return null}},setTimeout,clearTimeout,setInterval,clearInterval,console};
vm.createContext(sandbox);
vm.runInContext(fs.readFileSync('frontend/app.js','utf8').replace(/bootstrap\(\);\s*$/, ''),sandbox);
vm.runInContext(`
state.scene={scene_id:'ground_direction',status:'enabled',name:'地面方向控制'};
if(!hasCurrentPreparation()) throw Error('ground incorrectly requires trim');
openRun();
if($('startRunButton').disabled) throw Error('ground start disabled');
if($('airspeedLabel').textContent!=='地速') throw Error('ground units incorrect');
renderJob({id:'r1',status:'paused',payload:{}}, {active_run_id:'r1',steps:3,state:{heading_deg:12,speed_kn:5,wheel_deg:30,time:1.5}});
if($('startRunButton').textContent!=='继续运行'||$('startRunButton').disabled) throw Error('resume disabled');
if($('altitudeValue').textContent!=='12.000') throw Error('ground telemetry incorrect');
state.run=null;state.scene={scene_id:'engine_failure',status:'enabled'};
if(hasCurrentPreparation()) throw Error('airborne trim bypassed');
console.log('Frontend ground start, units, telemetry, pause/resume, airborne trim gate passed');
`,sandbox);
