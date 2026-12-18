#include "command_gate.hpp"
#include <cassert>
#include <limits>
#include <iostream>
int main(){
 CommandGate gate;CommandGate::Values actual{.1,.2,.3,.4,.5,.6},target=actual,speed;speed.fill(1);
 assert(gate.poll(1,actual,true).action==CommandGate::None);
 target[2]=.35;assert(gate.submit(target,speed,2));
 auto out=gate.poll(2.1,actual,true);assert(out.action==CommandGate::Target&&out.q[2]==.35&&out.q[1]==actual[1]);assert(out.speed[0]<=90./150.15);
 assert(gate.poll(2.2,actual,false).action==CommandGate::None);
 out=gate.poll(2.36,actual,true);assert(out.action==CommandGate::Hold&&out.q==actual);
 assert(gate.poll(2.5,actual,true).action==CommandGate::None);
 gate.submit(target,speed,3);gate.poll(3,actual,true);target[0]=std::numeric_limits<double>::quiet_NaN();assert(!gate.submit(target,speed,3.1));assert(gate.poll(3.1,actual,true).action==CommandGate::Hold);
 CommandGate restarted;assert(restarted.poll(4,actual,true).action==CommandGate::None);
 std::cout<<"PASS: read-only startup/restart, valid six-channel target, speed cap, invalid/stale feedback and one-shot timeout hold.\n";
}
