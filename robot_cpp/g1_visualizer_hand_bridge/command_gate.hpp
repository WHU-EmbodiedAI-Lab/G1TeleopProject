#pragma once
#include <array>
#include <cmath>
#include <algorithm>

// Independent of DDS/serial: startup never produces a position command.
struct CommandGate {
  using Values=std::array<double,6>;
  using Mask=std::array<bool,6>;
  enum Action {None,Target,Hold};
  struct Write {Action action=None;Values q{},speed{};Mask stopped{};};
  Values q{},speed{};double at=-1e30;bool received=false,active=false;
  // A later position packet (including one from a new owner) may never
  // reactivate a stopped motor. Reset only by servicing/restarting the bridge.
  Mask stopped{};
  bool submit(const Values& position,const Values& velocity,double now,const Mask& stop={}){
    for(int i=0;i<6;++i)if(!std::isfinite(position[i])||!std::isfinite(velocity[i])||position[i]<0||position[i]>1||
        (stop[i] ? velocity[i]!=-1. : velocity[i]<0||velocity[i]>1)){received=false;return false;}
    for(int i=0;i<6;++i)stopped[i]=stopped[i]||stop[i];
    q=position;speed=velocity;at=now;received=true;return true;
  }
  Write poll(double now,const Values& actual,bool fresh){
    Write out;out.stopped=stopped;
    for(double x:actual)if(!std::isfinite(x)||x<0||x>1)fresh=false;
    if(!fresh)return out;
    if(received&&now>=at&&now-at<=.35){
      active=true;out.action=Target;out.q=q;
      for(int i=0;i<6;++i)out.speed[i]=std::min(speed[i],90./150.15);
    }else if(active){active=false;out.action=Hold;out.q=actual;out.speed.fill(.05);}
    for(int i=0;i<6;++i)if(stopped[i])out.speed[i]=0.;
    return out;
  }
};
