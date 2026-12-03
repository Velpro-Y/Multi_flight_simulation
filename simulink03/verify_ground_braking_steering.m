function verify_ground_braking_steering(outputDir,initialSpeed,steeringEnableSpeed,touchdownOffset,trim)
% Test point 3-2, starting from ground roll or an offset above the runway.
if ~exist(outputDir,'dir'), mkdir(outputDir); end
model='beaver_agent_env_ground_brake';
load_system(fullfile(fileparts(mfilename('fullpath')),[model '.slx']));
cleanup=onCleanup(@() close_system(model,0)); %#ok<NASGU>
set_param(model,'FastRestart','off','LoggingToFile','off');
if nargin<2, initialSpeed=4; end
assert(isfinite(initialSpeed) && initialSpeed>0);
if nargin<3, steeringEnableSpeed=Inf; end
assert(steeringEnableSpeed>0);
if nargin<4, touchdownOffset=0; end
assert(isfinite(touchdownOffset) && touchdownOffset>=0);
approach=touchdownOffset>0;
stopTime=50; sampleTime=.01; targetAngle=75; nearStopKn=.5;
controlledApproach=nargin>=5 && ~isempty(trim);
if controlledApproach
    assert(approach && abs(initialSpeed-trim.state.U)<1e-8);
    stopTime=90;
end
mw=get_param(model,'ModelWorkspace');
g=getVariable(mw,'GroundStatic');
g.InitialPosition=[0 0 -1.44]; g.InitialPositionOffset=[0 0 -touchdownOffset];
g.InitialVelocity=[initialSpeed 0 0]; g.InitialAttitude=[0 0 0]; g.InitialAngularRates=[0 0 0];
if controlledApproach
    state=trim.state;
    g.InitialVelocity=[state.U state.V state.W];
    g.InitialAttitude=[state.phi state.theta state.psi];
    g.InitialAngularRates=[state.p state.q state.r];
end
g.PowerOff=0; g.ParkingBrakeCmd=0; g.GearDown=1;
g.BrakeSystemMode=1; g.BrakeMode=0; g.AutoBrakePreArm=1; g.AutoBrakeMinLevel=.15;
g.LeftBrakeManual=0; g.RightBrakeManual=0;
assignin(mw,'GroundStatic',g);
for name={'AileronCmd','ElevatorCmd','RudderCmd','Throttle_Left','Throttle_Right'}
    assignin('base',name{1},0);
end
if controlledApproach, add_ground_landing_controls(model,trim,-g.InitialPosition(3)); end
assignin('base','NoseWheelSteerCmdData',timeseries(deg2rad([targetAngle;targetAngle]),[0;stopTime]));
commandBlock=[model '/NoseWheelSteerCommand'];
set_param(commandBlock,'SampleTime',num2str(sampleTime));
port=get_param(commandBlock,'PortHandles');
line=get_param(port.Outport(1),'Line');
destinations=get_param(line,'DstPortHandle');
delete_line(line);
commandPort=port.Outport(1);
if isfinite(steeringEnableSpeed)
    commandPort=gateSteeringRequest(model,commandPort,steeringEnableSpeed,sampleTime);
end
add_block('simulink/Sinks/To Workspace',[model '/brakingTestWheelRequest'], ...
    'VariableName','brakingTestWheelRequest','SaveFormat','Timeseries','SampleTime',num2str(sampleTime));
requestLogger=get_param([model '/brakingTestWheelRequest'],'PortHandles');
add_line(model,commandPort,requestLogger.Inport(1),'autorouting','on');
rateOutput=add_ground_steering_rate_protection(model,commandPort);
for destination=destinations(:)'
    add_line(model,rateOutput,destination,'autorouting','on');
end

wheelPath=[model '/GroundContactTireSteering/ThreePointGroundDynamics/NoseGear/WheelKinematics'];
wheelPorts=get_param([wheelPath '/WheelCos'],'PortHandles');
wheelSource=get_param(get_param(wheelPorts.Inport(1),'Line'),'SrcPortHandle');
add_block('simulink/Sinks/To Workspace',[wheelPath '/brakingTestActualWheel'], ...
    'VariableName','brakingTestActualWheel','SaveFormat','Timeseries','SampleTime',num2str(sampleTime));
logger=get_param([wheelPath '/brakingTestActualWheel'],'PortHandles');
add_line(wheelPath,wheelSource,logger.Inport(1),'autorouting','on');
signals={'groundSpeedForSteering','noseSteeringLimitRad','leftMainBrakeCommand', ...
    'rightMainBrakeCommand','autoBrakeActive','wheelContact','phi','psi','Xe','Ye', ...
    'Ze','u','v','w','theta'};
for k=1:numel(signals)
    blocks=find_system(model,'LookUnderMasks','all','BlockType','ToWorkspace','VariableName',signals{k});
    assert(numel(blocks)==1,'Expected one model log for %s',signals{k});
    set_param(blocks{1},'SampleTime',num2str(sampleTime));
end

out=sim(model,'StopTime',num2str(stopTime),'MaxStep',num2str(sampleTime), ...
    'ReturnWorkspaceOutputs','on','SaveOutput','off');
actualLog=out.get('brakingTestActualWheel');
time=actualLog.Time(:); wheel=rad2deg(actualLog.Data(:));
assert(numel(wheel)==numel(time) && max(abs(diff(time)-sampleTime))<1e-7, ...
    'Unexpected actual wheel sampling');
speed=sampled(out,signals{1},time); limit=rad2deg(sampled(out,signals{2},time));
request=rad2deg(sampled(out,'brakingTestWheelRequest',time));
left=sampled(out,signals{3},time); right=sampled(out,signals{4},time);
active=sampled(out,signals{5},time)>.5;
contact=sampled(out,signals{6},time);
roll=rad2deg(sampled(out,signals{7},time)); heading=rad2deg(unwrap(sampled(out,signals{8},time)));
x=sampled(out,signals{9},time); y=sampled(out,signals{10},time);
clearance=-sampled(out,'Ze',time)+g.InitialPosition(3);
pitch=sampled(out,'theta',time);
u=sampled(out,'u',time); v=sampled(out,'v',time); w=sampled(out,'w',time);
sink=-u.*sin(pitch)+(v.*sind(roll)+w.*cosd(roll)).*cos(pitch);
assert(size(contact,2)==3,'Expected individual contact states for three wheels');
grounded=all(contact>.5,2);
anyContact=any(contact>.5,2);
firstContact=find(anyContact,1);
firstAllContact=find(grounded,1);
firstActive=find(active,1);
knots=speed/.5144444444;
stopIndex=find(knots<=nearStopKn,1);
lostContact=~grounded;
if approach
    lostContact=false(size(time));
    if ~isempty(firstContact), lostContact(firstContact:end)=~anyContact(firstContact:end); end
    if ~isempty(firstAllContact), lostContact(firstAllContact:end)=~grounded(firstAllContact:end); end
end
unsafeIndex=find(lostContact | abs(roll)>=10,1);
endIndex=numel(time);
if ~isempty(stopIndex), endIndex=stopIndex; end
if ~isempty(unsafeIndex) && unsafeIndex<endIndex, endIndex=unsafeIndex; end
safe=isempty(unsafeIndex) || unsafeIndex>endIndex;
window=1:endIndex;
turnIndex=find(request(window)>0,1);
afterRamp=[];
if ~isempty(turnIndex), afterRamp=window(time(window)>=time(turnIndex)+targetAngle/30); end
expectedLimit=rad2deg(g.NoseSteerAngleLowSpeed+(g.NoseSteerAngleHighSpeed-g.NoseSteerAngleLowSpeed).* ...
    min(1,max(0,(speed-g.NoseSteerLowSpeed)/(g.NoseSteerHighSpeed-g.NoseSteerLowSpeed))));
errorDeg=max(abs(limit(window)-expectedLimit(window)));
trackingError=NaN;
if ~isempty(afterRamp), trackingError=max(abs(wheel(afterRamp)-limit(afterRamp))); end
braking=window;
if approach, braking=window(active(window)); end
checks=struct('initial_speed_valid',abs(speed(1)-initialSpeed)<.01, ...
    'near_stop_reached',~isempty(stopIndex) && stopIndex<=endIndex, ...
    'grounded_and_safe',safe, ...
    'min_autobrake_applied',~isempty(braking) && all(active(braking(1):endIndex)) && ...
        all(abs(left(braking)-g.AutoBrakeMinLevel)<1e-6) && all(abs(right(braking)-g.AutoBrakeMinLevel)<1e-6), ...
    'speed_schedule_verified',errorDeg<1e-5 && limit(endIndex)>limit(1) && abs(limit(endIndex)-75)<1e-5, ...
    'actual_wheel_within_limit',all(abs(wheel(window))<=limit(window)+1e-5), ...
    'wheel_tracks_limit',~isempty(afterRamp) && trackingError<.1 && wheel(endIndex)>74.9, ...
    'right_turn_observed',~isempty(turnIndex) && heading(endIndex)-heading(turnIndex)>1);
if isfinite(steeringEnableSpeed)
    checks.steering_enabled_below_threshold=~isempty(turnIndex) && ...
        all(abs(wheel(1:turnIndex-1))<1e-6) && all(abs(request(turnIndex:endIndex)-targetAngle)<1e-6) && ...
        all(speed(window(request(window)>0))<=steeringEnableSpeed+1e-6);
end
scope='ground_roll';
if approach
    scope='near_touchdown_and_ground_roll';
    checks.prearmed_before_touchdown=g.AutoBrakePreArm==1 && ~isempty(firstContact) && firstContact>1;
    checks.no_braking_before_contact=checks.prearmed_before_touchdown && ...
        ~any(active(1:firstContact-1)) && all(abs(left(1:firstContact-1))<1e-6) && ...
        all(abs(right(1:firstContact-1))<1e-6);
    checks.activated_on_touchdown=checks.prearmed_before_touchdown && ~isempty(firstActive) && ...
        firstActive>=firstContact && firstActive<=firstContact+1 && firstActive<=endIndex;
    checks.stable_ground_contact_before_turn=~isempty(firstAllContact) && ~isempty(turnIndex) && ...
        firstAllContact<=turnIndex;
end
if controlledApproach
    scope='controlled_approach_and_ground_roll';
    checks.approach_initial_state=abs(clearance(1)-touchdownOffset)<1e-6 && sink(1)>0 && ...
        ~anyContact(1) && ~isempty(firstContact);
end
armed=g.AutoBrakePreArm==1 & true(size(time));
trace=table(time,knots,speed,request,limit,wheel,left,right,armed,active,anyContact,grounded,roll,heading,x,y, ...
    clearance,sink,rad2deg(pitch), ...
    'VariableNames',{'time_s','ground_speed_kn','schedule_speed_m_s','wheel_request_deg','wheel_limit_deg', ...
    'actual_wheel_deg','left_brake','right_brake','auto_brake_prearmed','auto_brake_active', ...
    'any_wheel_contact','all_wheels_contact', ...
    'roll_deg','heading_deg','x_m','y_m','height_above_ground_reference_m','sink_rate_m_s','pitch_deg'});
writetable(trace,fullfile(outputDir,'trajectory.csv'));
summary=struct('test_point','3-2','scope',scope,'model',[model '.slx'], ...
    'sample_time_s',sampleTime,'near_stop_threshold_kn',nearStopKn,'initial_speed_kn',knots(1), ...
    'initial_vertical_offset_m',touchdownOffset,'first_contact_s',time(firstContact), ...
    'initial_sink_rate_m_s',sink(1),'touchdown_sink_rate_m_s',sink(firstContact), ...
    'all_wheels_contact_s',time(firstAllContact),'auto_brake_activation_s',time(firstActive), ...
    'first_unsafe_time_s',time(unsafeIndex), ...
    'steering_enable_speed_m_s',steeringEnableSpeed,'steering_start_s',time(turnIndex), ...
    'steering_start_speed_kn',knots(turnIndex),'limit_at_steering_start_deg',limit(turnIndex), ...
    'analysis_end_s',time(endIndex),'final_speed_kn',knots(endIndex), ...
    'initial_limit_deg',limit(1),'final_limit_deg',limit(endIndex),'final_actual_wheel_deg',wheel(endIndex), ...
    'max_schedule_error_deg',errorDeg,'max_wheel_tracking_error_after_ramp_deg',trackingError, ...
    'max_abs_roll_deg',max(abs(roll(window))),'heading_change_deg',heading(endIndex)-heading(1), ...
    'autobrake_level',g.AutoBrakeMinLevel,'dify_calls',0,'checks',checks, ...
    'passed',all(structfun(@(value) logical(value),checks)));
fid=fopen(fullfile(outputDir,'summary.json'),'w'); assert(fid>=0);
fileCleanup=onCleanup(@() fclose(fid)); %#ok<NASGU>
fprintf(fid,'%s\n',jsonencode(summary,'PrettyPrint',true));
fprintf('BRAKING_STEERING %s\n',jsonencode(summary));
end

function output=gateSteeringRequest(model,command,threshold,sampleTime)
add_block('simulink/Signal Routing/Mux',[model '/BrakingTestVelocity'],'Inputs','2');
vel=get_param([model '/BrakingTestVelocity'],'PortHandles');
names={'u','v'};
for k=1:2
    blocks=find_system(model,'SearchDepth',1,'BlockType','ToWorkspace','VariableName',names{k});
    assert(numel(blocks)==1,'Expected one body velocity logger for %s',names{k});
    ports=get_param(blocks{1},'PortHandles');
    velocity=get_param(get_param(ports.Inport(1),'Line'),'SrcPortHandle');
    add_line(model,velocity,vel.Inport(k),'autorouting','on');
end
add_block('simulink/User-Defined Functions/Fcn',[model '/BrakingTestSpeed'], ...
    'Expr','sqrt(u(1)^2+u(2)^2)');
add_block('simulink/Signal Routing/Switch',[model '/BrakingTestSteeringGate'], ...
    'Criteria','u2 > Threshold','Threshold',num2str(threshold,17));
add_block('simulink/Sources/Constant',[model '/BrakingTestCentered'],'Value','0');
add_block('simulink/Discrete/Zero-Order Hold',[model '/BrakingTestHeldRequest'], ...
    'SampleTime',num2str(sampleTime));
add_line(model,'BrakingTestVelocity/1','BrakingTestSpeed/1');
add_line(model,'BrakingTestSpeed/1','BrakingTestSteeringGate/2');
add_line(model,'BrakingTestCentered/1','BrakingTestSteeringGate/1');
gating=get_param([model '/BrakingTestSteeringGate'],'PortHandles');
add_line(model,command,gating.Inport(3),'autorouting','on');
add_line(model,'BrakingTestSteeringGate/1','BrakingTestHeldRequest/1');
ports=get_param([model '/BrakingTestHeldRequest'],'PortHandles');
output=ports.Outport(1);
end

function data=sampled(out,name,time)
signal=out.get(name);
assert(numel(signal.Time)==numel(time) && max(abs(signal.Time(:)-time))<1e-8, ...
    'Sample times do not match for %s',name);
data=squeeze(signal.Data);
if size(data,1)~=numel(time), data=data.'; end
assert(size(data,1)==numel(time) && all(isfinite(data(:))),'Invalid samples for %s',name);
end
