// shm.cc - System V shared memory: shmget, shmat, shmdt and shmctl.
//
// Every Junction process lives in one address space, so a segment is just a
// range of anonymous memory that belongs to no process. It is reserved from
// the global region allocator (like a process's own region), so it outlives
// the process that created it, and shmat returns the same address in every
// process. That is exactly what PostgreSQL's EXEC_BACKEND mode needs: exec'd
// backends reattach the postmaster's segment at the address it recorded.
//
// Limitations: a segment can only be attached at its own address, and
// SHM_RDONLY is not enforced.

#include <sys/ipc.h>
#include <sys/mman.h>
#include <sys/shm.h>

#include <algorithm>
#include <cerrno>
#include <ctime>
#include <map>
#include <vector>

#include "junction/bindings/sync.h"
#include "junction/junction.h"
#include "junction/kernel/ksys.h"
#include "junction/kernel/mm.h"
#include "junction/kernel/proc.h"
#include "junction/kernel/usys.h"

namespace junction {
namespace {

struct ShmSegment {
  int id;
  key_t key;
  size_t size;      // requested size, reported as shm_segsz
  size_t map_len;   // page-aligned length actually reserved
  uintptr_t addr;
  mode_t mode;
  uid_t uid, gid, cuid, cgid;
  pid_t cpid, lpid;
  time_t atime, dtime, ctime;
  bool removed;
  std::vector<pid_t> attached;  // one entry per shmat, by process
};

rt::Mutex shm_lock;
std::map<int, ShmSegment> segments;  // by id
std::map<key_t, int> key_to_id;      // excludes IPC_PRIVATE and removed ones
int next_id = 1;

bool ProcessAlive(pid_t pid) {
  std::shared_ptr<Process> p = Process::Find(pid);
  return p && !p->exited();
}

// Drops attachments of processes that have exited (Linux detaches on exit).
size_t LiveAttachCount(ShmSegment &seg) {
  std::erase_if(seg.attached, [](pid_t pid) { return !ProcessAlive(pid); });
  return seg.attached.size();
}

void FreeSegment(ShmSegment &seg) {
  KernelMUnmap(reinterpret_cast<void *>(seg.addr), seg.map_len);
  MemoryMap::FreeGlobalRegion(seg.addr, seg.map_len);
}

// Frees a removed segment once nothing is attached. Returns true if freed.
bool MaybeDestroy(std::map<int, ShmSegment>::iterator it) {
  if (!it->second.removed || LiveAttachCount(it->second) > 0) return false;
  FreeSegment(it->second);
  segments.erase(it);
  return true;
}

long CreateSegment(key_t key, size_t size, int shmflg) {
  if (size == 0) return -EINVAL;
  size_t map_len = PageAlign(size);
  Status<uintptr_t> base = MemoryMap::AllocateGlobalRegion(map_len);
  if (!base) return -ENOMEM;
  Status<void *> mem =
      KernelMMap(reinterpret_cast<void *>(*base), map_len,
                 PROT_READ | PROT_WRITE, MAP_FIXED_NOREPLACE | MAP_NORESERVE);
  if (!mem || *mem != reinterpret_cast<void *>(*base)) {
    if (mem) KernelMUnmap(*mem, map_len);
    MemoryMap::FreeGlobalRegion(*base, map_len);
    return -ENOMEM;
  }

  int id = next_id++;
  uid_t uid = GetCfg().get_uid();
  gid_t gid = GetCfg().get_gid();
  segments[id] = ShmSegment{.id = id,
                            .key = key,
                            .size = size,
                            .map_len = map_len,
                            .addr = *base,
                            .mode = static_cast<mode_t>(shmflg & 0777),
                            .uid = uid,
                            .gid = gid,
                            .cuid = uid,
                            .cgid = gid,
                            .cpid = myproc().get_pid(),
                            .lpid = 0,
                            .atime = 0,
                            .dtime = 0,
                            .ctime = time(nullptr),
                            .removed = false,
                            .attached = {}};
  if (key != IPC_PRIVATE) key_to_id[key] = id;
  return id;
}

}  // namespace

long usys_shmget(key_t key, size_t size, int shmflg) {
  rt::ScopedLock g(shm_lock);
  if (key == IPC_PRIVATE) return CreateSegment(key, size, shmflg);

  auto kit = key_to_id.find(key);
  if (kit == key_to_id.end()) {
    if (!(shmflg & IPC_CREAT)) return -ENOENT;
    return CreateSegment(key, size, shmflg);
  }
  if ((shmflg & IPC_CREAT) && (shmflg & IPC_EXCL)) return -EEXIST;
  ShmSegment &seg = segments.at(kit->second);
  if (size > seg.size) return -EINVAL;
  return seg.id;
}

intptr_t usys_shmat(int shmid, const void *shmaddr, int shmflg) {
  rt::ScopedLock g(shm_lock);
  auto it = segments.find(shmid);
  if (it == segments.end()) return -EINVAL;
  ShmSegment &seg = it->second;

  uintptr_t want = reinterpret_cast<uintptr_t>(shmaddr);
  if (want && (shmflg & SHM_RND)) want &= ~(uintptr_t{SHMLBA} - 1);
  // There is only one address space, so the segment is only ever at one
  // address.
  if (want && want != seg.addr) return -EINVAL;

  pid_t pid = myproc().get_pid();
  seg.attached.push_back(pid);
  seg.lpid = pid;
  seg.atime = time(nullptr);
  return static_cast<intptr_t>(seg.addr);
}

long usys_shmdt(const void *shmaddr) {
  rt::ScopedLock g(shm_lock);
  uintptr_t addr = reinterpret_cast<uintptr_t>(shmaddr);
  pid_t pid = myproc().get_pid();
  for (auto it = segments.begin(); it != segments.end(); ++it) {
    ShmSegment &seg = it->second;
    if (seg.addr != addr) continue;
    auto a = std::find(seg.attached.begin(), seg.attached.end(), pid);
    if (a == seg.attached.end()) return -EINVAL;
    seg.attached.erase(a);
    seg.lpid = pid;
    seg.dtime = time(nullptr);
    MaybeDestroy(it);
    return 0;
  }
  return -EINVAL;
}

long usys_shmctl(int shmid, int cmd, struct shmid_ds *buf) {
  rt::ScopedLock g(shm_lock);
  auto it = segments.find(shmid);
  if (it == segments.end()) return -EINVAL;
  ShmSegment &seg = it->second;

  switch (cmd) {
    case IPC_STAT:
    case SHM_STAT:
    case SHM_STAT_ANY: {
      if (!buf) return -EFAULT;
      struct shmid_ds ds = {};
      ds.shm_perm.__key = seg.key;
      ds.shm_perm.uid = seg.uid;
      ds.shm_perm.gid = seg.gid;
      ds.shm_perm.cuid = seg.cuid;
      ds.shm_perm.cgid = seg.cgid;
      ds.shm_perm.mode = seg.mode | (seg.removed ? SHM_DEST : 0);
      ds.shm_segsz = seg.size;
      ds.shm_atime = seg.atime;
      ds.shm_dtime = seg.dtime;
      ds.shm_ctime = seg.ctime;
      ds.shm_cpid = seg.cpid;
      ds.shm_lpid = seg.lpid;
      ds.shm_nattch = LiveAttachCount(seg);
      *buf = ds;
      return cmd == IPC_STAT ? 0 : seg.id;
    }
    case IPC_SET:
      if (!buf) return -EFAULT;
      seg.uid = buf->shm_perm.uid;
      seg.gid = buf->shm_perm.gid;
      seg.mode = (seg.mode & ~0777) | (buf->shm_perm.mode & 0777);
      seg.ctime = time(nullptr);
      return 0;
    case IPC_RMID:
      if (!seg.removed) {
        seg.removed = true;
        if (seg.key != IPC_PRIVATE) key_to_id.erase(seg.key);
      }
      MaybeDestroy(it);
      return 0;
    case SHM_LOCK:
    case SHM_UNLOCK:
      return 0;
    default:
      return -EINVAL;
  }
}

}  // namespace junction
