function add_ground_landing_controls(model,trim,groundHeight)
% Approach and flare feedback for the 50 ft landing verification.
names={'Ze','u','v','w','phi','theta','psi','p','q','r'};
% Expose the actual auto-brake activation to the temporary test controller.
ground=[model '/GroundContactTireSteering'];
log=get_param([ground '/LogAutoBrakeActive'],'PortHandles');
source=get_param(get_param(log.Inport(1),'Line'),'SrcPortHandle');
add_block('simulink/Sinks/Out1',[ground '/ApproachTouchdown']);
touchdown=get_param([ground '/ApproachTouchdown'],'PortHandles');
add_line(ground,source,touchdown.Inport(1),'autorouting','on');
ports=get_param(ground,'PortHandles');

add_block('simulink/Signal Routing/Mux',[model '/ApproachObservations'],'Inputs','11');
inputs=get_param([model '/ApproachObservations'],'PortHandles');
for k=1:numel(names)
    logs=find_system(model,'SearchDepth',1,'BlockType','ToWorkspace','VariableName',names{k});
    assert(numel(logs)==1,'Expected one state logger for %s',names{k});
    log=get_param(logs{1},'PortHandles');
    signal=get_param(get_param(log.Inport(1),'Line'),'SrcPortHandle');
    add_line(model,signal,inputs.Inport(k),'autorouting','on');
end
add_block('simulink/Signal Attributes/Data Type Conversion',[model '/ApproachBrakeActive'], ...
    'OutDataTypeStr','double');
brakeActive=get_param([model '/ApproachBrakeActive'],'PortHandles');
add_line(model,ports.Outport(end),brakeActive.Inport(1),'autorouting','on');
add_line(model,brakeActive.Outport(1),inputs.Inport(11),'autorouting','on');
add_block('simulink/Discrete/Zero-Order Hold',[model '/ApproachSample'],'SampleTime','0.02');
add_block('simulink/User-Defined Functions/MATLAB Function',[model '/ApproachControl']);
chart=find(sfroot,'-isa','Stateflow.EMChart','Path',[model '/ApproachControl']);
chart.Script=sprintf([ ...
    'function [aileron,elevator,rudder,throttle]=control(s)\n' ...
    'if s(11)>0.5\n' ...
    '    aileron=0; elevator=0; rudder=0; throttle=0; return\n' ...
    'end\n' ...
    'h=-s(1)-%.17g; u=s(2); v=s(3); w=s(4); phi=s(5); theta=s(6);\n' ...
    'sink=-u*sin(theta)+(v*sin(phi)+w*cos(phi))*cos(theta);\n' ...
    'flare=min(1,max(0,1-h/7));\n' ...
    'targetSink=3-2.2*flare;\n' ...
    'pitchTarget=%.17g+0.03*flare+0.035*(sink-targetSink);\n' ...
    'targetRate=min(0.10,max(-0.10,0.9*(pitchTarget-theta)));\n' ...
    'elevator=min(0.04,max(-0.08,%.17g-0.40*(targetRate-s(9))));\n' ...
    'aileron=min(0.14,max(-0.14,%.17g+0.30*(phi-%.17g)+0.15*s(8)));\n' ...
    'rudder=min(0.12,max(-0.18,%.17g+0.2*s(7)+0.3*s(10)));\n' ...
    'throttle=min(0.35,max(0,%.17g+0.025*(%.17g-u)));\n' ...
    'end\n'],groundHeight,trim.state.theta,trim.elevator,trim.aileron,trim.state.phi, ...
    trim.rudder,trim.throttle_left,trim.state.U);
add_line(model,'ApproachObservations/1','ApproachSample/1');
add_line(model,'ApproachSample/1','ApproachControl/1');
controls=get_param([model '/ApproachControl'],'PortHandles');
blocks={'AileronCmd','ElevatorCmd','RudderCmd','Throttle_Left','Throttle_Right'};
for k=1:numel(blocks)
    block=[model '/' blocks{k}];
    port=get_param(block,'PortHandles');
    line=get_param(port.Outport(1),'Line');
    destinations=get_param(line,'DstPortHandle');
    name=get_param(line,'Name');
    delete_line(line);
    delete_block(block);
    for destination=destinations(:)'
        connection=add_line(model,controls.Outport(min(k,4)),destination,'autorouting','on');
        if ~isempty(name), set_param(connection,'Name',name); end
    end
end
end
