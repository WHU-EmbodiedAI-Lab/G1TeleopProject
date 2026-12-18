"""Prepare bundled visual geometry (Python, numpy and fast-simplification 0.2)."""
from pathlib import Path
import xml.etree.ElementTree as ET
import sys, json, shutil
import numpy as np
import fast_simplification as fs

folder=Path(sys.argv[1])
out=Path(__file__).resolve().parents[1]/'Sources/G1Controller/Model'
root=ET.parse(folder/'g1_29dof_mode_15_brainco_hand.urdf')
joints={el.find('child').get('link'):el for el in root.findall('joint')}
sites=[]
data=bytearray()
def numbers(node,k):
    return [float(v) for v in node.get(k,'0 0 0').split()] if node is not None else [0.,0.,0.]
def add_mesh(file):
    stl=np.fromfile(file,offset=84,dtype=[('n','<3f'),('p','<3f',(3,)),('a','<u2')])
    points,ids=np.unique(stl['p'].reshape(-1,3),axis=0,return_inverse=True)
    tri=ids.reshape(-1,3).astype(np.int32)
    if len(tri)>750:
        points,tri=fs.simplify(points,tri,target_count=max(750,int(len(tri)*.21)))
    normals=np.zeros_like(points)
    for i in range(3):
        a,b,c=points[tri[:,i]],points[tri[:,(i+1)%3]],points[tri[:,(i+2)%3]]
        s,t=b-a,c-a
        s/=np.maximum(np.linalg.norm(s,axis=1,keepdims=True),1e-14)
        t/=np.maximum(np.linalg.norm(t,axis=1,keepdims=True),1e-14)
        np.add.at(normals,tri[:,i],np.cross(s,t))
    normals/=np.maximum(np.linalg.norm(normals,axis=1,keepdims=True),1e-14)
    assert len(points)<65536
    offset=len(data)
    data.extend(np.hstack((points,normals)).astype('<f4').tobytes())
    data.extend(tri.astype('<u2').tobytes())
    while len(data)%4:data.append(0)
    return dict(offset=offset,vertices=len(points),triangles=len(tri))
index=0
for link in root.findall('link'):
    name=link.get('name')
    site=dict(name=name)
    if name in joints:
        j=joints[name]
        site.update(parent=j.find('parent').get('link'),xyz=numbers(j.find('origin'),'xyz'),
                    rpy=numbers(j.find('origin'),'rpy'),axis=numbers(j.find('axis'),'xyz'))
        if j.get('type')=='revolute' and any(k in name for k in ('hip','knee','ankle','waist','torso','shoulder','elbow','wrist')):
            site['index']=index
            site['limits']=[float(j.find('limit').get(k)) for k in ['lower','upper']]
            index+=1
    v=link.find('visual')
    if v is not None:
        assert numbers(v.find('origin'),'xyz')==numbers(v.find('origin'),'rpy')==[0,0,0]
        site.update(dark=v.find('material').get('name')=='dark' or 'tip' in name,
                    **add_mesh(folder/v.find('geometry/mesh').get('filename')))
    sites.append(site)
assert index==29
print([x['name'] for x in sites if 'index' in x])
(out/'g1.bin').write_bytes(data)
(out/'g1.json').write_text(json.dumps(sites,indent=2)+'\n')
shutil.copyfile(folder/'UNITREE_LICENSE',out/'UNITREE_LICENSE.txt')
