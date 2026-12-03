function verify_ground_steering_rate(outputDir)
% Test point 2-3 with an equivalent tiller step and actual nose-wheel angle.
if ~exist(outputDir,'dir'), mkdir(outputDir); end
startKn=3.5; commandTime=1; sampleTime=.01; stopTime=5; angleLimit=75; rateRequirement=15;
model='beaver_agent_env_ground_brake';
sourceFile=fullfile(fileparts(mfilename('fullpath')),[model '.slx']);
cases=struct([]);
for useProtection=[false true]
    load_system(sourceFile);
    cleanup=onCleanup(@() close_system(model,0));
    set_param(model,'LoggingToFile','off','FastRestart','off');
    mw=get_param(model,'ModelWorkspace');
    g=getVariable(mw,'GroundStatic');
    g.InitialPosition=[0 0 -1.44]; g.InitialPositionOffset=[0 0 0];
    g.InitialVelocity=[startKn*.5144444444 0 0];
    g.InitialAttitude=[0 0 0]; g.InitialAngularRates=[0 0 0];
    g.PowerOff=0; g.ParkingBrakeCmd=0; g.GearDown=1;
    g.BrakeSystemMode=0; g.BrakeMode=0;
    g.LeftBrakeManual=0; g.RightBrakeManual=0; g.AutoBrakePreArm=0;
    assignin(mw,'GroundStatic',g);
    for name={'AileronCmd','ElevatorCmd','RudderCmd','Throttle_Left','Throttle_Right'}
        assignin('base',name{1},0);
    end
    if useProtection
        commandBlock=[model '/NoseWheelSteerCommand'];
        % The production source is a held command. Match its discrete update
        % inputs here while injecting the test step from the workspace.
        set_param(commandBlock,'SampleTime',num2str(sampleTime));
        ports=get_param(commandBlock,'PortHandles');
        commandPort=ports.Outport(1);
        line=get_param(commandPort,'Line');
        destinations=get_param(line,'DstPortHandle');
        delete_line(line);
        rateOutput=add_ground_steering_rate_protection(model,commandPort);
        for port=destinations(:)'
            add_line(model,rateOutput,port,'autorouting','on');
        end
    end
    wheelPath=[model '/GroundContactTireSteering/ThreePointGroundDynamics/NoseGear/WheelKinematics'];
    wheelPorts=get_param([wheelPath '/WheelCos'],'PortHandles');
    wheelSource=get_param(get_param(wheelPorts.Inport(1),'Line'),'SrcPortHandle');
    add_block('simulink/Sinks/To Workspace',[wheelPath '/rateTestActualWheel'], ...
        'VariableName','rateTestActualWheel','SaveFormat','Timeseries','SampleTime',num2str(sampleTime));
    logger=get_param([wheelPath '/rateTestActualWheel'],'PortHandles');
    add_line(wheelPath,wheelSource,logger.Inport(1),'autorouting','on');

    for direction=[1 -1]
        target=direction*angleLimit;
        assignin('base','NoseWheelSteerCmdData', ...
            timeseries(deg2rad([0;target;target]),[0;commandTime;stopTime]));
        out=sim(model,'StopTime',num2str(stopTime),'MaxStep',num2str(sampleTime), ...
            'ReturnWorkspaceOutputs','on','SaveOutput','off');
        logged=out.get('rateTestActualWheel');
        time=logged.Time(:); actual=rad2deg(logged.Data(:));
        assert(numel(actual)==numel(time) && all(isfinite([time;actual])) && all(diff(time)>0), ...
            'Invalid actual steering angle time series');
        assert(max(abs(diff(time)-sampleTime))<1e-7,'Unexpected angle logging interval');
        achieved=direction*actual;
        from10=find(time>=commandTime & achieved>=.10*angleLimit,1);
        to90=find(time>=commandTime & achieved>=.90*angleLimit,1);
        attained=find(time>=commandTime & achieved>=angleLimit-.05,1);
        duration=NaN; peakRate=NaN; rampRate=NaN; riseTime=NaN;
        if ~isempty(attained), duration=time(attained)-commandTime; end
        if ~isempty(from10) && ~isempty(to90)
            riseTime=time(to90)-time(from10);
            if to90>from10
                peaks=diff(achieved(from10:to90))./diff(time(from10:to90));
                peakRate=max(peaks);
                rampRate=(achieved(to90)-achieved(from10))/riseTime;
            end
        end
        speed=hypot(values(out.u),values(out.v))/.5144444444;
        roll=rad2deg(values(out.phi)); contact=values(out.wheelContact);
        safe=all(isfinite([speed;roll;contact])) && max(abs(roll))<10 && all(contact>.5);
        mode='native';
        if useProtection, mode='rate_protected'; end
        turn='right';
        if direction<0, turn='left'; end
        name=[mode '_' turn];
        trace=table(time,target*(time>=commandTime),actual, ...
            'VariableNames',{'time_s','requested_angle_deg','actual_nose_wheel_angle_deg'});
        writetable(trace,fullfile(outputDir,[name '.csv']));
        metric=struct('case_id',name,'target_angle_deg',target, ...
            'centered_before_step',all(abs(actual(time<commandTime))<1e-6), ...
            'peak_angle_deg',direction*max(achieved),'attained_angle',~isempty(attained), ...
            'settled_at_target',abs(actual(end)-target)<.05, ...
            'rise_time_10_to_90_s',riseTime,'time_to_target_s',duration, ...
            'peak_observed_rate_deg_s',peakRate,'mean_10_to_90_rate_deg_s',rampRate, ...
            'finite_rate_measurable',isfinite(peakRate),'safe_and_grounded',safe, ...
            'initial_speed_kn',speed(1),'max_speed_kn',max(speed), ...
            'final_speed_kn',speed(end),'max_abs_roll_deg',max(abs(roll)));
        metric.passed=metric.centered_before_step && metric.attained_angle && ...
            metric.settled_at_target && safe && rateRequirement<=peakRate+1e-6;
        cases=[cases;metric]; %#ok<AGROW>
    end
    clear cleanup
end
summary=struct('test_point','2-3','model',[model '.slx'],'initial_speed_kn',startKn, ...
    'command_time_s',commandTime,'stop_time_s',stopTime,'sample_time_s',sampleTime, ...
    'required_rate_deg_s',rateRequirement,'protected_chain_passed',all([cases(3:4).passed]), ...
    'dify_calls',0,'cases',cases);
fid=fopen(fullfile(outputDir,'summary.json'),'w'); assert(fid>=0);
fileCleanup=onCleanup(@() fclose(fid)); %#ok<NASGU>
fprintf(fid,'%s\n',jsonencode(summary,'PrettyPrint',true));
fprintf('STEERING_RATE %s\n',jsonencode(summary));
end

function data=values(signal)
if isa(signal,'timeseries'), data=signal.Data; else, data=signal; end
data=data(:);
end
