// Uses the official Unitree BrainCo topics and installed Stark SDK.
#include "stark-sdk.h"
#include "param.h"
#include "command_gate.hpp"
#include "hand_identity.hpp"
#include "stark_touch.hpp"
#include <unitree/robot/channel/channel_subscriber.hpp>
#include <unitree/robot/channel/channel_publisher.hpp>
#include <unitree/idl/go2/MotorCmds_.hpp>
#include <unitree/idl/go2/MotorStates_.hpp>
#include <atomic>
#include <mutex>
#include <csignal>
#include <thread>
#include <vector>
#include <filesystem>
#include <sys/file.h>
#include <fcntl.h>
#include <unistd.h>
#include <cstring>
#include <cerrno>
#include <set>

std::atomic<bool> running{true};
std::atomic<bool> restarting{false};
void stop(int signal){restarting=signal==SIGUSR1;running=false;}
double now(){return std::chrono::duration<double>(std::chrono::steady_clock::now().time_since_epoch()).count();}
using Commands=unitree_go::msg::dds_::MotorCmds_;
using States=unitree_go::msg::dds_::MotorStates_;

// Revo2 position+speed writes require speed >= 1. Only the velocity API
// defines zero as stop. Never send a suspect encoder value back as a target,
// even in the timeout/shutdown hold. Finger IDs in the SDK are one-based.
static void apply_hand_write(DeviceHandler* handle,uint8_t id,const CommandGate::Write& write,
                             CommandGate::Mask& issued){
 bool isolated=false;
 for(int i=0;i<6;++i)if(write.stopped[i]){
  isolated=true;
  if(!issued[i] || write.action!=CommandGate::None){
   stark_set_finger_speed(handle,id,static_cast<StarkFingerId>(i+1),0);
   issued[i]=true;
  }
 }
 if(write.action==CommandGate::None)return;
 uint16_t positions[6]{},speeds[6]{};
 for(int i=0;i<6;++i)if(!write.stopped[i]){
  positions[i]=uint16_t(std::lround(write.q[i]*1000));
  speeds[i]=uint16_t(std::lround(write.speed[i]*1000));
  if(speeds[i]==0)isolated=true;
 }
 if(!isolated){
  stark_set_finger_positions_and_speeds(handle,id,positions,speeds,6);
  return;
 }
 for(int i=0;i<6;++i)if(!write.stopped[i]){
  const auto axis=static_cast<StarkFingerId>(i+1);
  if(speeds[i])stark_set_finger_position_with_speed(handle,id,axis,positions[i],speeds[i]);
  else stark_set_finger_speed(handle,id,axis,0);
 }
}

void worker(DeviceHandler* handle,uint8_t id,const std::string side,unsigned hw){
 g1_touch::Reader touch(handle,id,side,hw);
 std::mutex mutex;CommandGate gate;CommandGate::Mask issued{};
 unitree::robot::ChannelSubscriber<Commands> subscriber("rt/brainco/"+side+"/cmd");
 subscriber.InitChannel([&](const void* value){
  const auto& message=*static_cast<const Commands*>(value);std::lock_guard<std::mutex> lock(mutex);
  if(message.cmds().size()!=6){gate.received=false;return;}
  CommandGate::Values q,speed;CommandGate::Mask stop{};
  for(int i=0;i<6;++i){
   const auto& cmd=message.cmds()[i];
   if(cmd.mode()!=0 && cmd.mode()!=0x53){gate.received=false;return;}
   stop[i]=cmd.mode()==0x53;q[i]=cmd.q();speed[i]=cmd.dq();
  }
  gate.submit(q,speed,now(),stop);
 });
 unitree::robot::ChannelPublisher<States> publisher("rt/brainco/"+side+"/state");publisher.InitChannel();
 States message;message.states().resize(6);bool announced=false;unsigned long commands=0,holds=0;
 std::cout<<side<<": connected, read-only until a fresh valid command arrives"<<std::endl;
 while(running){
  auto started=std::chrono::steady_clock::now();auto status=stark_get_motor_status(handle,id);
  CommandGate::Values actual{};bool valid=status!=nullptr;
  if(status){
   for(int i=0;i<6;++i){actual[i]=status->positions[i]/1000.;valid=valid&&status->positions[i]<=1000;message.states()[i].q()=actual[i];message.states()[i].dq()=status->speeds[i]/1000.;message.states()[i].tau_est()=status->currents[i]/1000.;}
   if(valid){
    for(int i=0;i<6;++i){
     message.states()[i].reserve()[0]=0x47314631u;
     message.states()[i].reserve()[1]=issued[i]?1u:0u;
    }
    publisher.Write(message);
    if(!announced){announced=true;std::cout<<side<<": state publishing, motion writes="<<commands<<std::endl;}
   }
   free_motor_status_data(status);
  }
  // Serialize the final decision with submit so no earlier target can
  // follow an accepted stop. Missing feedback still permits a new stop.
  CommandGate::Write write;
  {
   std::lock_guard<std::mutex> lock(mutex);
   if(!running)gate.received=false;
   write=gate.poll(now(),actual,valid);
   apply_hand_write(handle,id,write,issued);
  }
  if(write.action==CommandGate::Hold){++holds;std::cout<<side<<": command timeout/invalid, holding feedback once; writes="<<commands<<", holds="<<holds<<std::endl;}
  else if(write.action==CommandGate::Target)++commands;
  if(valid && running) touch.poll(started+std::chrono::milliseconds(40));
  std::this_thread::sleep_until(started+std::chrono::milliseconds(40));
 }
 subscriber.CloseChannel();
 // A requested shutdown may hold measured positions only after this process accepted control.
 {std::lock_guard<std::mutex> lock(mutex);gate.received=false;}
 CommandGate::Values actual{};bool fresh=false;
 if(gate.active){
  if(auto status=stark_get_motor_status(handle,id)){
   for(int i=0;i<6;++i)actual[i]=status->positions[i]/1000.;
   fresh=true;free_motor_status_data(status);
  }
 }
 const auto final_write=gate.poll(now(),actual,fresh);
 apply_hand_write(handle,id,final_write,issued);
 if(final_write.action==CommandGate::Hold)++holds;
 modbus_close(handle);
 std::cout<<side<<": stopped; motion writes="<<commands<<", holds="<<holds<<std::endl;
}

int main(int argc,char** argv){
 std::signal(SIGINT,stop);std::signal(SIGTERM,stop);std::signal(SIGUSR1,stop);auto options=param::helper(argc,argv);
 // Lock our process separately. The Stark SDK acquires its own exclusive
 // serial-port lock; flocking a second /dev/ttyUSB fd first blocks the SDK itself.
 int instance=open("/home/unitree/g1_visualizer_hand_bridge/.bridge.lock",O_CREAT|O_RDWR,0600);
 if(instance<0||flock(instance,LOCK_EX|LOCK_NB)!=0){std::cerr<<"Bridge already running or process lock unavailable: "<<std::strerror(errno)<<std::endl;return 2;}
 unitree::robot::ChannelFactory::Instance()->Init(0,options["network_interface"].as<std::string>());init_logging(LogLevel::LOG_LEVEL_ERROR);
 std::vector<std::thread> threads;std::set<std::string> bound;bool connected[2]={false,false};int scan=0;
 while(running&&(!connected[0]||!connected[1])){
 std::vector<std::string> ports;for(const auto& file:std::filesystem::directory_iterator("/dev")){auto p=file.path().string();if(!bound.count(p)&&(p.rfind("/dev/ttyUSB",0)==0||p.rfind("/dev/ttyHAND",0)==0||p.rfind("/dev/ttyUN",0)==0))ports.push_back(p);}std::sort(ports.begin(),ports.end());
 for(int side=0;side<2&&running;++side){if(connected[side])continue;bool found=false;
  for(auto port=ports.begin();port!=ports.end();++port){
   uint8_t id=side?0x7f:0x7e;uint32_t baud=460800;
   auto handle=modbus_open(port->c_str(),baud);if(!handle){std::cerr<<*port<<": SDK could not open serial port (permissions or already in use)"<<std::endl;continue;}
   CDeviceInfo* info=nullptr;
   for(int attempt=0;attempt<3&&!info&&running;++attempt){std::this_thread::sleep_for(std::chrono::milliseconds(100));info=stark_get_device_info(handle,id);}
   // A hand can have a saved non-default ID/baud. Official SDK discovery reads
   // identification only, and is restricted to an unbound serial port.
   if(!info&&scan>0&&scan%6==1&&running){
    modbus_close(handle);handle=nullptr;std::cout<<*port<<": read-only ID/baud discovery"<<std::endl;
    auto config=auto_detect_modbus_revo2(port->c_str(),true);
    if(config){id=config->slave_id;baud=config->baudrate;free_device_config(config);handle=modbus_open(port->c_str(),baud);if(handle)info=stark_get_device_info(handle,id);}
    if(!handle){std::cerr<<*port<<": no response to SDK ID/baud discovery"<<std::endl;continue;}
   }
   bool match=info&&(side?(info->sku_type==SkuType::SKU_TYPE_SMALL_RIGHT||info->sku_type==SkuType::SKU_TYPE_MEDIUM_RIGHT):(info->sku_type==SkuType::SKU_TYPE_SMALL_LEFT||info->sku_type==SkuType::SKU_TYPE_MEDIUM_LEFT));
   if(!info)std::cerr<<*port<<": no device response for hand ID "<<int(id)<<std::endl;
   else if(!match)std::cerr<<*port<<": hand SKU "<<int(info->sku_type)<<" does not match requested side"<<std::endl;
   if(match && !write_hand_identity("/run/g1-brainco", side ? "right" : "left", *port, id, baud,
                                    int(info->hardware_type), int(info->sku_type), info->serial_number, info->firmware_version)) {
    std::cerr<<"Could not write hand identity; check /run/g1-brainco"<<std::endl;
   }
   const unsigned hw = info ? unsigned(info->hardware_type) : 0u;
   if(info)free_device_info(info);
   if(!match){modbus_close(handle);continue;}
   stark_set_finger_unit_mode(handle,id,FINGER_UNIT_MODE_NORMALIZED);
   std::cout<<(side?"right":"left")<<": "<<*port<<", ID="<<int(id)<<", baud="<<baud<<std::endl;
   bound.insert(*port);threads.emplace_back(worker,handle,id,side?"right":"left",hw);ports.erase(port);connected[side]=found=true;break;
  }
  if(!found)std::cerr<<(side?"right":"left")<<": no matching response; retrying in 10 seconds (other hand remains online)"<<std::endl;
 }
 ++scan;
 if(!connected[0]||!connected[1])for(int wait=0;wait<100&&running;++wait)std::this_thread::sleep_for(std::chrono::milliseconds(100));
 }
 for(auto& thread:threads)thread.join();close(instance);return restarting?75:0;
}
