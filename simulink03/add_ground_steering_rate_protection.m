function output = add_ground_steering_rate_protection(model, commandPort)
% Use discrete updates so an operating point can resume with a new command.
add_block('simulink/Sources/Clock',[model '/RtClock']);
add_block('simulink/Discrete/Zero-Order Hold',[model '/RtClockSample'],'SampleTime','0.01');
add_block('simulink/Signal Routing/Mux',[model '/RtRateInput'],'Inputs','2');
add_block('simulink/User-Defined Functions/MATLAB Function',[model '/RtWheelRate']);
chart=find(sfroot,'-isa','Stateflow.EMChart','Path',[model '/RtWheelRate']);
chart.Script=sprintf(['function angle=rate(u)\npersistent value lastTime\n' ...
    'if isempty(value), value=0; lastTime=-1; end\n' ...
    'if u(2)>lastTime+1e-9\n' ...
    'limit=30*pi/180*0.01; value=value+min(limit,max(-limit,u(1)-value)); lastTime=u(2);\n' ...
    'end\nangle=value;\nend\n']);
add_line(model,'RtClock/1','RtClockSample/1');
add_line(model,'RtClockSample/1','RtRateInput/2');
inputs=get_param([model '/RtRateInput'],'PortHandles');
add_line(model,commandPort,inputs.Inport(1),'autorouting','on');
add_line(model,'RtRateInput/1','RtWheelRate/1');
ports=get_param([model '/RtWheelRate'],'PortHandles');
output=ports.Outport(1);
end
