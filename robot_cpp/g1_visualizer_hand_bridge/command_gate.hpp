#pragma once
#include <array>
#include <cmath>
#include <algorithm>

// Independent of DDS/serial: startup never produces a position command.
struct CommandGate {
  using Values=std::array<double,6>;
  enum Action {None,Target,Hold};
  struct Write {Action action=None;Values q{},speed{};};
  Values q{},speed{};double at=-1e30;bool received=false,active=false;
  bool submit(const Values& position,const Values& velocity,double now){
    for(int i=0;i<6;++i)if(!std::isfinite(position[i])||!std::isfinite(velocity[i])||position[i]<0||position[i]>1||velocity[i]<0||velocity[i]>1){received=false;return false;}
    q=position;speed=velocity;at=now;received=true;return true;
  }
  Write poll(double now,const Values& actual,bool fresh){
    for(double x:actual)if(!std::isfinite(x)||x<0||x>1)fresh=false;
    if(!fresh)return {};
    if(received&&now>=at&&now-at<=.35){active=true;Write out;out.action=Target;out.q=q;for(int i=0;i<6;++i)out.speed[i]=std::min(speed[i],90./150.15);return out;}
    if(active){active=false;Write out;out.action=Hold;out.q=actual;out.speed.fill(.05);return out;}
    return {};
  }
};
