function verify_scene3_pilot_experiments(outputDir)
% Original test points 1-1 and 2-1, with an explicit cockpit input adapter.
if ~exist(outputDir,'dir'), mkdir(outputDir); end
static=verifyStatic(outputDir);
turns=struct([]);
for pilot=1:2
    command=struct('nose_wheel_deg',75*(3-2*pilot),'active_pilot',pilot, ...
        'large_angle_test',true,'steering_rate_deg_s',30,'differential_throttle',0);
    id=sprintf('pilot_%d',pilot);
    requestFile=fullfile(outputDir,[id '_request.json']);
    resultFile=fullfile(outputDir,[id '_result.json']);
    writeJson(requestFile,command);
    run_ground_uturn_demo(requestFile,resultFile);
    result=jsondecode(fileread(resultFile));
    metric=struct('active_pilot',result.active_pilot,'actual_wheel_deg',result.max_actual_front_wheel_angle_deg, ...
        'heading_change_deg',result.heading_change_deg,'max_ground_speed_kn',result.max_speed_kn, ...
        'time_s',result.duration_s,'passed',result.passed && result.max_speed_kn>=5 && ...
        sign(result.heading_change_deg)==sign(command.nose_wheel_deg) && result.max_actual_front_wheel_angle_deg>=75-1e-5);
    turns=[turns;metric]; %#ok<AGROW>
end
summary=struct('static_1_1',static,'turns_2_1',turns,'passed',static.passed && all([turns.passed]),'dify_calls',0);
writeJson(fullfile(outputDir,'summary.json'),summary);
disp(jsonencode(summary));
end

function result=verifyStatic(outputDir)
model='beaver_agent_env_ground_static_preserved';
load_system(fullfile(fileparts(mfilename('fullpath')),[model '.slx']));
cleanup=onCleanup(@() close_system(model,0)); %#ok<NASGU>
set_param(model,'LoggingToFile','off');
mw=get_param(model,'ModelWorkspace'); g=getVariable(mw,'GroundStatic');
g.InitialPosition=[0 0 -1.44]; g.InitialPositionOffset=[0 0 0];
g.InitialVelocity=[0 0 0]; g.InitialAttitude=[0 0 0]; g.InitialAngularRates=[0 0 0];
g.ParkingBrakeCmd=1; g.PowerOff=1;
assignin(mw,'GroundStatic',g);
for name={'AileronCmd','ElevatorCmd','RudderCmd','Throttle_Left','Throttle_Right'}
    assignin('base',name{1},0);
end
aircraft=evalin('base','aircraft');
rudder=aircraft.Surfaces(3).Surfaces(1);
rudderLimit=rad2deg(min(abs([rudder.MinimumValue,rudder.MaximumValue])));
% Columns are tiller, pedal, pedal/nose coupling, expected wheel angle.
inputs=[0 0 1 0;0 -1 1 -6;0 1 1 6;-75 0 1 -75;75 0 1 75; ...
    -75 -1 1 -75;75 1 1 75;40 -1 1 34;40 1 1 46;0 1 0 0;0 -1 0 0];
count=size(inputs,1);
times=(0:count)';
commands=zeros(count,2);
for k=1:count
    [commands(k,1),commands(k,2)]=scene3_pilot_controls(inputs(k,1:2),[0 0],1,logical(inputs(k,3)),rudderLimit);
end
assignin('base','NoseWheelSteerCmdData',timeseries(deg2rad([commands(:,1);commands(end,1)]),times));
assignin('base','StaticRudderData',timeseries(deg2rad([commands(:,2);commands(end,2)]),times));
path=[model '/RudderCmd'];
ports=get_param(path,'PortHandles'); line=get_param(ports.Outport(1),'Line');
destinations=get_param(line,'DstPortHandle'); delete_line(line); delete_block(path);
add_block('simulink/Sources/From Workspace',[model '/PedalRudder'], ...
    'VariableName','StaticRudderData','Interpolate','off','OutputAfterFinalValue','Holding final value');
rports=get_param([model '/PedalRudder'],'PortHandles');
for destination=destinations(:)'
    line=add_line(model,rports.Outport(1),destination,'autorouting','on');
    set_param(line,'Name','Rudder');
end
logSignal(model,rports.Outport(1),'staticRudder');
wheelPath=[model '/GroundContactTireSteering/ThreePointGroundDynamics/NoseGear/WheelKinematics'];
wp=get_param([wheelPath '/WheelCos'],'PortHandles');
source=get_param(get_param(wp.Inport(1),'Line'),'SrcPortHandle');
logSignal(wheelPath,source,'staticWheel');
out=sim(model,'StopTime',num2str(count),'MaxStep','0.01','ReturnWorkspaceOutputs','on','SaveOutput','off');
wheel=out.get('staticWheel'); actual=rad2deg(wheel.Data(:));
rud=out.get('staticRudder'); actualRudder=rad2deg(rud.Data(:));
assert(all(abs(wheel.Time-rud.Time)<1e-8));
sampleTimes=times(1:end-1)+.5;
wheelAtStage=interp1(wheel.Time,actual,sampleTimes,'previous');
rudderAtStage=interp1(rud.Time,actualRudder,sampleTimes,'previous');
correct=abs(wheelAtStage-inputs(:,4))<1e-5 & abs(rudderAtStage+rudderLimit*inputs(:,2))<1e-5;
contact=out.get('wheelContact');
u=out.get('u'); v=out.get('v');
stationary=max(hypot(u.Data(:),v.Data(:)))<.005;
grounded=all(contact.Data(:)>.5);
tableResult=table(sampleTimes,inputs(:,1),inputs(:,2),logical(inputs(:,3)),inputs(:,4),wheelAtStage,rudderAtStage,correct, ...
    'VariableNames',{'time_s','tiller_deg','pedal','pedal_nose_enabled','expected_wheel_deg','actual_wheel_deg','applied_rudder_deg','passed'});
writetable(tableResult,fullfile(outputDir,'static_1_1.csv'));
result=struct('checks_passed',sum(correct),'checks_total',numel(correct), ...
    'stationary',stationary,'all_wheels_contact',grounded,'passed',all(correct) && stationary && grounded);
end

function logSignal(parent,source,name)
add_block('simulink/Sinks/To Workspace',[parent '/' name], ...
    'VariableName',name,'SaveFormat','Timeseries','SampleTime','0.01');
ports=get_param([parent '/' name],'PortHandles');
add_line(parent,source,ports.Inport(1),'autorouting','on');
end

function writeJson(path,value)
fid=fopen(path,'w'); assert(fid>=0);
cleanup=onCleanup(@() fclose(fid)); %#ok<NASGU>
fprintf(fid,'%s\n',jsonencode(value,'PrettyPrint',true));
end
