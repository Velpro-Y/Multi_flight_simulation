function verify_scene3_takeoff(outputDir,caseNames)
% Model-adapted checks for runway steering, crosswind takeoff and engine loss.
if ~exist(outputDir,'dir'), mkdir(outputDir); end
definitions={ ...
    'rudder_2_2', 2, 0, 0, 120, 0, 0; ...
    'crosswind_3_1_forward', 3, 0, 0, 86, 35, .05; ...
    'crosswind_3_1_aft', 3, 0, 0, 86, 35, -.05; ...
    'left_4_1', 4, -1, 0, 86, 5, 0; ...
    'right_4_1', 4, 1, 0, 86, 5, 0; ...
    'left_4_2', 5, -1, 55, 86, 5, 0; ...
    'right_4_2', 5, 1, 55, 86, 5, 0; ...
    'crosswind_3_1_forward_low', 3, 0, 0, 86, 5, .05; ...
    'crosswind_3_1_aft_low', 3, 0, 0, 86, 5, -.05};
if nargin<2, caseNames=definitions(:,1); end
for k=1:numel(caseNames)
    assert(any(strcmp(definitions(:,1),caseNames{k})),'Unknown takeoff case %s',caseNames{k});
end
cases=cell(numel(caseNames),1);
for k=1:numel(caseNames)
    row=find(strcmp(definitions(:,1),caseNames{k}),1);
    cases{k}=runCase(outputDir,definitions{row,1},cell2mat(definitions(row,2:end)));
end
summary=struct('cases',{cases},'passed',all(cellfun(@(item) item.passed,cases)),'dify_calls',0);
writeJson(fullfile(outputDir,'summary.json'),summary);
end

function result=runCase(folder,caseId,config)
model='beaver_agent_env_ground_brake';
load_system(fullfile(fileparts(mfilename('fullpath')),[model '.slx']));
cleanup=onCleanup(@() close_system(model,0)); %#ok<NASGU>
set_param(model,'LoggingToFile','off');
mw=get_param(model,'ModelWorkspace'); g=getVariable(mw,'GroundStatic');
g.InitialPosition=[0 0 -1.44]; g.InitialPositionOffset=[0 0 0];
g.InitialVelocity=[0 0 0]; g.InitialAttitude=[0 0 0]; g.InitialAngularRates=[0 0 0];
g.PowerOff=0; g.ParkingBrakeCmd=0; g.GearDown=1; g.BrakeSystemMode=0;
g.BrakeMode=0; g.LeftBrakeManual=0; g.RightBrakeManual=0; g.AutoBrakePreArm=0;
if config(5)>0, g.RunwayMu=min(g.RunwayMu,.4); end
cgShift=config(6);
if cgShift~=0
    flightState=evalin('base','state');
    cg=flightState.CenterOfGravity;
    cg(1)=cg(1)+cgShift;
    flightState.CenterOfGravity=cg;
    assignin('base','state',flightState);
    g.GearPositions(:,1)=g.GearPositions(:,1)-cgShift;
end
assignin(mw,'GroundStatic',g);
for name={'AileronCmd','ElevatorCmd','RudderCmd','Throttle_Left','Throttle_Right'}
    assignin('base',name{1},0);
end
sampleTime=.02;
stepString=num2str(sampleTime);
assignin('base','TestRunwayConfig',config);
signals={'u','v','w','phi','theta','psi','p','q','r','Ye','Ze','Xe','wheelContact', ...
    'leftMainBrakeCommand','rightMainBrakeCommand'};
add_block('simulink/Signal Routing/Mux',[model '/TestRunwayState'],'Inputs','11');
state=get_param([model '/TestRunwayState'],'PortHandles');
for k=1:numel(signals)
    logs=find_system(model,'LookUnderMasks','all','BlockType','ToWorkspace','VariableName',signals{k});
    assert(numel(logs)==1,'Expected one state log for %s',signals{k});
    set_param(logs{1},'SampleTime',stepString);
    if k<=11
        in=get_param(logs{1},'PortHandles');
        source=get_param(get_param(in.Inport(1),'Line'),'SrcPortHandle');
        add_line(model,source,state.Inport(k),'autorouting','on');
    end
end
add_block('simulink/Discrete/Zero-Order Hold',[model '/TestRunwaySample'],'SampleTime',stepString);
add_block('simulink/Sources/Constant',[model '/TestRunwayConfig'],'Value','TestRunwayConfig');
add_block('simulink/User-Defined Functions/MATLAB Function',[model '/TestRunwayControl']);
chart=find(sfroot,'-isa','Stateflow.EMChart','Path',[model '/TestRunwayControl']);
chart.Script=sprintf('function c=run(s,config)\nc=scene3_takeoff_controls(s,config);\nend\n');
add_block('simulink/Signal Routing/Demux',[model '/TestRunwayCommands'],'Outputs','12');
add_line(model,'TestRunwayState/1','TestRunwaySample/1');
add_line(model,'TestRunwaySample/1','TestRunwayControl/1');
add_line(model,'TestRunwayConfig/1','TestRunwayControl/2');
add_line(model,'TestRunwayControl/1','TestRunwayCommands/1');
ports=get_param([model '/TestRunwayCommands'],'PortHandles');
commands={'AileronCmd','ElevatorCmd','RudderCmd','Throttle_Left','Throttle_Right','NoseWheelSteerCommand','GearDownValue'};
for k=1:numel(commands)
    source=ports.Outport(k);
    if k==6, source=add_ground_steering_rate_protection(model,source); end
    replaceSource(model,commands{k},source);
end
brakePath=[model '/GroundContactTireSteering/RunwayDeviationBrakeController'];
groundPath=[model '/GroundContactTireSteering'];
brakeNames={'ManualLeftBrake','ManualRightBrake'};
for k=1:2
    injection=sprintf('TestRunwayBrakeInput%d',k);
    add_block('simulink/Sources/In1',[groundPath '/' injection]);
    inner=sprintf('TestRunwayBrake%d',k);
    add_block('simulink/Sources/In1',[brakePath '/' inner]);
    outerPort=get_param([groundPath '/' injection],'PortHandles');
    brakeControl=get_param(brakePath,'PortHandles');
    add_line(groundPath,outerPort.Outport(1),brakeControl.Inport(end),'autorouting','on');
    pin=get_param([brakePath '/' inner],'PortHandles');
    replaceSource(brakePath,brakeNames{k},pin.Outport(1));
    ground=get_param(groundPath,'PortHandles');
    add_line(model,ports.Outport(k+10),ground.Inport(end),'autorouting','on');
end
add_block('simulink/Sinks/Stop Simulation',[model '/TestRunwayStop']);
add_line(model,'TestRunwayCommands/10','TestRunwayStop/1');
control=get_param([model '/TestRunwayControl'],'PortHandles');
logSignal(model,control.Outport(1),'runwayCommand',stepString);

wheelPath=[model '/GroundContactTireSteering/ThreePointGroundDynamics/NoseGear/WheelKinematics'];
wp=get_param([wheelPath '/WheelCos'],'PortHandles');
wheelSource=get_param(get_param(wp.Inport(1),'Line'),'SrcPortHandle');
logSignal(wheelPath,wheelSource,'runwayActualWheel',stepString);
engines={'Propulsion_Left','Propulsion_Right'};
for k=1:2
    engine=get_param([model '/' engines{k}],'PortHandles');
    logSignal(model,engine.Outport(1),sprintf('runwayEngine%d',k),stepString);
end
windSource=installWind(model,config(5)*.5144444444);
logSignal([model '/Environment Model'],windSource,'runwayWindBody',stepString);

out=sim(model,'StopTime','100','MaxStep',stepString,'ReturnWorkspaceOutputs','on','SaveOutput','off');
logs=[signals,{'runwayCommand','runwayActualWheel','runwayEngine1','runwayEngine2','runwayWindBody'}];
wheel=out.get('runwayActualWheel');
time=wheel.Time(:);
values=cell(size(logs));
for k=1:numel(logs), values{k}=samples(out.get(logs{k}),time); end
speed=hypot(values{1},values{2})/.5144444444;
roll=rad2deg(values{4}); heading=rad2deg(unwrap(values{6}));
y=values{10}; h=-values{11}-1.44; x=values{12};
contact=values{13}>.5; leftBrake=values{14}; rightBrake=values{15};
control=values{16}; angle=rad2deg(values{17});
left=values{18}(:,1); right=values{19}(:,1); wind=values{20};
fault=find(control(:,8)~=0,1);
lift=find(~any(contact,2) & h>0.10,1);
gearUp=find(control(:,7)==0,1);
maxRoll=max(abs(roll));
groundEnd=numel(time);
if ~isempty(lift), groundEnd=lift; end
maxDeviation=max(abs(y(1:groundEnd)))/.3048;
checks=struct('safe_roll',maxRoll<=10 && max(abs(y))<30, ...
    'wind_coupled',max(abs(vecnorm(wind,2,2)-config(5)*.5144444444))<1e-6);
failureAlert='';
if config(1)==2
    pedal=find(control(:,9)>0);
    checks.reached_120kn=max(speed)>=120;
        checks.no_takeoff=isempty(lift) && all(any(contact,2));
    checks.pedal_nose_isolated=~isempty(pedal) && max(abs(angle(pedal)))<.05;
    appliedRudder=abs(rad2deg(control(pedal,3)));
    checks.rudder_limit_decreases=numel(pedal)>1 && all(diff(appliedRudder)<=1e-6) && ...
        appliedRudder(end)<appliedRudder(1)-.5;
    checks.right_turn=~isempty(pedal) && heading(end)>heading(pedal(1))+.25;
else
    checks.took_off=~isempty(lift) && h(end)>=50*.3048;
    checks.centerline_30ft=maxDeviation<=30;
    if config(1)>=4
        checks.failure_injected=~isempty(fault) && control(fault,8)==config(2);
        failedThrust=left; operatingThrust=right;
        if config(2)==1, failedThrust=right; operatingThrust=left; end
        checks.actual_thrust_split=~isempty(fault) && all(abs(failedThrust(fault:end))<1e-6) && ...
            all(operatingThrust(fault:end)>0);
        if checks.failure_injected && checks.actual_thrust_split
            failureAlert='RIGHT_ENGINE_FAILURE';
            if config(2)==-1, failureAlert='LEFT_ENGINE_FAILURE'; end
        end
        checks.correct_trigger=~isempty(fault) && (config(1)==4 && fault==1 || ...
            config(1)==5 && fault>1 && speed(fault)>=config(3) && all(speed(1:fault-1)<config(3)));
        checks.gear_retracted_after_35ft=~isempty(gearUp) && h(gearUp)>=35*.3048 && ...
            ~any(contact(gearUp,:));
    end
end
trace=table(time,speed,heading,roll,x,y,h,angle,rad2deg(control(:,3)),control(:,9),left,right,control(:,7),control(:,8), ...
    any(contact,2),all(contact,2),wind(:,1),wind(:,2),wind(:,3),leftBrake,rightBrake, ...
    'VariableNames',{'time_s','ground_speed_kn','heading_deg','roll_deg','x_m','y_m','height_m','actual_wheel_deg', ...
    'rudder_deg','rudder_limit_deg','left_thrust_n','right_thrust_n','gear_down','engine_failure', ...
    'any_wheel_contact','all_wheels_contact','wind_u_m_s','wind_v_m_s','wind_w_m_s','left_brake','right_brake'});
writetable(trace,fullfile(folder,[caseId '.csv']));
result=struct('case_id',caseId,'crosswind_kn',config(5),'cg_shift_m',cgShift,'runway_mu',g.RunwayMu,'duration_s',time(end), ...
    'max_speed_kn',max(speed),'max_abs_roll_deg',maxRoll,'final_height_ft',h(end)/.3048, ...
    'max_ground_deviation_ft',maxDeviation,'liftoff_s',time(lift),'liftoff_speed_kn',speed(lift), ...
    'failure_s',time(fault),'failure_speed_kn',speed(fault),'gear_retraction_s',time(gearUp), ...
    'failure_alert',failureAlert, ...
    'checks',checks,'passed',all(structfun(@(value) logical(value),checks)));
writeJson(fullfile(folder,[caseId '.json']),result);
disp(jsonencode(result));
end

function source=installWind(model,crosswind)
environment=[model '/Environment Model'];
wind=[environment '/StaticZeroWind'];
set_param(wind,'Value',mat2str([0;crosswind;0],17));
ports=get_param(wind,'PortHandles');
line=get_param(ports.Outport(1),'Line');
destinations=get_param(line,'DstPortHandle');
delete_line(line);
dcm=get_param([environment sprintf('/Rotation Angles to\nDirection Cosine Matrix')],'PortHandles');
add_block('simulink/Math Operations/Product',[environment '/RunwayWindBody'], ...
    'Inputs','2','Multiplication','Matrix(*)');
product=get_param([environment '/RunwayWindBody'],'PortHandles');
add_line(environment,dcm.Outport(1),product.Inport(1),'autorouting','on');
add_line(environment,ports.Outport(1),product.Inport(2),'autorouting','on');
source=product.Outport(1);
for destination=destinations(:)', add_line(environment,source,destination,'autorouting','on'); end
end

function replaceSource(model,name,source)
path=[model '/' name];
ports=get_param(path,'PortHandles');
line=get_param(ports.Outport(1),'Line');
destinations=get_param(line,'DstPortHandle');
signalName=get_param(line,'Name');
delete_line(line); delete_block(path);
for destination=destinations(:)'
    connection=add_line(model,source,destination,'autorouting','on');
    if ~isempty(signalName), set_param(connection,'Name',signalName); end
end
end

function logSignal(parent,source,name,step)
add_block('simulink/Sinks/To Workspace',[parent '/' name], ...
    'VariableName',name,'SaveFormat','Timeseries','SampleTime',step);
port=get_param([parent '/' name],'PortHandles');
add_line(parent,source,port.Inport(1),'autorouting','on');
end

function data=samples(log,time)
assert(numel(log.Time)==numel(time) && max(abs(log.Time(:)-time))<1e-7,'Unexpected sample times');
data=squeeze(log.Data);
if size(data,1)~=numel(time), data=data.'; end
assert(size(data,1)==numel(time) && all(isfinite(data(:))),'Invalid model signal samples');
end

function writeJson(path,value)
fid=fopen(path,'w'); assert(fid>=0);
cleanup=onCleanup(@() fclose(fid)); %#ok<NASGU>
fprintf(fid,'%s\n',jsonencode(value,'PrettyPrint',true));
end
