function [wheelDeg,rudderDeg] = scene3_pilot_controls(captain,firstOfficer,activePilot,pedalNoseEnabled,rudderLimitDeg)
% Each station supplies [tiller degrees, normalized pedal]. Positive steers right.
command=captain;
if activePilot==2, command=firstOfficer; end
tiller=max(-75,min(75,command(1)));
pedal=max(-1,min(1,command(2)));
wheelDeg=max(-75,min(75,tiller+6*pedal*double(pedalNoseEnabled)));
rudderDeg=-rudderLimitDeg*pedal;
end
