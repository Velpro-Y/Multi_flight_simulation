function command=scene3_takeoff_controls(state,config)
% Reference controller for the scene-three runway tests, in SI and radians.
persistent failed pedalTest lifted
if isempty(failed)
    failed=0;
    pedalTest=false;
    lifted=false;
end
mode=config(1); failSide=config(2);
u=state(1); v=state(2); phi=state(4); theta=state(5); yaw=state(6);
p=state(7); q=state(8); r=state(9); y=state(10); h=-state(11)-1.44;
speed=hypot(u,v); speedKn=speed/.5144444444;
crossVelocity=u*sin(yaw)+v*cos(yaw);
if mode==4 || (mode==5 && speedKn>=config(3)), failed=failSide; end
if mode==2 && speedKn>=80, pedalTest=true; end
if mode~=2 && h>1, lifted=true; end

headingTarget=max(-.18,min(.18,-.044*y-.095*crossVelocity));
yawError=headingTarget-yaw;
rudderTrim=-.0374*min(1,speed/35);
failureRudder=failed*min(.28,.17*(43/max(speed,24))^2);
rudder=max(-.45,min(.45,rudderTrim+failureRudder-1.1*yawError+.7*r));
wheelLimit=max(1.35,30/(1+(speed/7)^4));
wheelBias=-failed*23/(1+(speed/8)^3);
wheelDeg=max(-wheelLimit,min(wheelLimit,rad2deg(2*yawError-.78*r)+wheelBias));
rudderLimitDeg=0;
if mode==2 && speedKn>=78, wheelDeg=0; end
if pedalTest
    rudderLimitDeg=6-3*min(1,max(0,(speedKn-80)/40));
    [wheelDeg,pedalRudderDeg]=scene3_pilot_controls([0,1],[0,0],1,false,rudderLimitDeg);
    rudder=deg2rad(pedalRudderDeg);
end
if lifted, wheelDeg=0; end

pitchTarget=0;
if mode~=2 && speedKn>=config(4)
    pitchTarget=min(.20,.012*(speedKn-config(4))+.15);
end
pitchRate=max(-.15,min(.15,1.15*(pitchTarget-theta)));
elevator=max(-.16,min(.09,-.48*(pitchRate-q)));
rollTarget=0;
if lifted, rollTarget=max(-.09,min(.09,-.016*y-.04*crossVelocity)); end
windAileron=.20*min(1,config(5)/35);
aileron=max(-.30,min(.30,windAileron+1.0*(phi-rollTarget)+.37*p));

left=1; right=1;
brakeDemand=0;
if failed~=0 && ~lifted
    power=min(1,.60+.014*speedKn);
    left=power; right=power;
    gain=max(0,1-speedKn/55);
    brakeDemand=gain*max(-.32,min(.32,2.8*yawError-1.6*r));
elseif mode==3 && ~lifted && speedKn<35
    diffPower=min(.40,max(-.40,1.15*yawError-.80*r));
    left=1+min(diffPower,0);
    right=1-max(diffPower,0);
end
if failed==-1, left=0; end
if failed==1, right=0; end
gear=1;
if mode>=4 && lifted && h>=35*.3048, gear=0; end
done=(mode==2 && speedKn>=120) || (mode~=2 && lifted && h>=50*.3048);
unsafe=abs(phi)>=deg2rad(10) || abs(y)>30 || h < -0.5 || (~lifted && abs(yaw)>deg2rad(35));
command=[aileron;elevator;rudder;left;right;deg2rad(wheelDeg);gear;failed;rudderLimitDeg;double(done || unsafe); ...
         max(-brakeDemand,0);max(brakeDemand,0)];
end
