#include "types.h"
#include "param.h"
#include "riscv.h"
#include "defs.h"
#include "fs.h"
#include "buf.h"

struct superblock sb;

// Minimal in-memory inode representation for readi()
struct inode {
    uint dev;
    uint inum;
    int ref;
    int valid;
    int16_t type;
    uint32_t size;
    uint32_t addrs[NDIRECT + 1];
};

// Read the super block from disk via DMA.
static void readsb(int dev, struct superblock *sbp) {
    struct buf *bp = bread(dev, 1);
    memmove(sbp, bp->data, sizeof(*sbp));
    brelse(bp);
}

// Init fs
void fsinit(int dev) {
    readsb(dev, &sb);
    if (sb.magic != FSMAGIC) {
        panic("fsinit: invalid superblock magic");
    }
}

// Read an on-disk dinode by inode number via DMA (matching 64-byte slot layout in mkfs.py).
static int read_dinode(int dev, uint inum, struct dinode *dip) {
    if (inum == 0 || inum >= sb.ninodes)
        return -1;
    uint slot = inum - 1;
    uint bno = sb.inodestart + (slot / 8);
    uint off = (slot % 8) * 64;
    struct buf *bp = bread(dev, bno);
    memmove(dip, bp->data + off, sizeof(*dip));
    brelse(bp);
    return 0;
}

// Real inode read (reads direct blocks via DMA-backed bread()).
int readi(struct inode *ip, int user_dst, uint32_t dst, uint off, uint n) {
    (void)user_dst;
    if (ip == 0)
        return -1;
    struct dinode di;
    if (read_dinode(1, ip->inum, &di) < 0)
        return -1;
    if (off >= di.size)
        return 0;
    if (off + n > di.size)
        n = di.size - off;

    uint tot = 0;
    uchar *out = (uchar *)dst;
    while (tot < n) {
        uint cur_off = off + tot;
        uint bidx = cur_off / BSIZE;
        uint boff = cur_off % BSIZE;
        uint m = BSIZE - boff;
        if (m > n - tot)
            m = n - tot;
        if (bidx >= NDIRECT)
            break;
        uint addr = di.addrs[bidx];
        if (addr == 0)
            break;
        struct buf *bp = bread(1, addr);
        memmove(out + tot, bp->data + boff, m);
        brelse(bp);
        tot += m;
    }
    return (int)tot;
}

// List entries from root directory inode (inum = ROOTINO) directly from disk.
int fs_list_root(char names[][DIRSIZ + 1], uint sizes[], uint inums[], uint types[], int max_entries) {
    struct dinode root_di;
    if (read_dinode(1, ROOTINO, &root_di) < 0)
        return 0;
    if (root_di.type != T_DIR || root_di.addrs[0] == 0)
        return 0;

    struct buf *bp = bread(1, root_di.addrs[0]);
    struct dirent *de = (struct dirent *)bp->data;
    int max_de = BSIZE / (int)sizeof(struct dirent);
    int count = 0;

    for (int i = 0; i < max_de && count < max_entries; i++) {
        if (de[i].inum == 0)
            continue;
        strncpy(names[count], de[i].name, DIRSIZ);
        names[count][DIRSIZ] = '\0';
        inums[count] = de[i].inum;

        struct dinode ent_di;
        if (read_dinode(1, de[i].inum, &ent_di) == 0) {
            sizes[count] = ent_di.size;
            types[count] = (uint)ent_di.type;
        } else {
            sizes[count] = 0;
            types[count] = 0;
        }
        count++;
    }
    brelse(bp);
    return count;
}

// Read a named file from root directory directly from disk via DMA.
// Returns number of bytes read, or -1 if not found.
int fs_read_file(const char *name, char *out_buf, int max_len) {
    if (name == 0 || name[0] == '\0' || max_len <= 1)
        return -1;

    struct dinode root_di;
    if (read_dinode(1, ROOTINO, &root_di) < 0)
        return -1;
    if (root_di.type != T_DIR || root_di.addrs[0] == 0)
        return -1;

    struct buf *bp = bread(1, root_di.addrs[0]);
    struct dirent *de = (struct dirent *)bp->data;
    int max_de = BSIZE / (int)sizeof(struct dirent);
    uint found_inum = 0;

    for (int i = 0; i < max_de; i++) {
        if (de[i].inum == 0)
            continue;
        if (strncmp(de[i].name, name, DIRSIZ) == 0) {
            found_inum = de[i].inum;
            break;
        }
    }
    brelse(bp);

    if (found_inum == 0)
        return -1;

    struct dinode fdi;
    if (read_dinode(1, found_inum, &fdi) < 0)
        return -1;

    uint to_read = fdi.size;
    if (to_read > (uint)(max_len - 1))
        to_read = (uint)(max_len - 1);

    uint tot = 0;
    for (uint bidx = 0; bidx < NDIRECT && tot < to_read; bidx++) {
        if (fdi.addrs[bidx] == 0)
            break;
        uint m = BSIZE;
        if (m > to_read - tot)
            m = to_read - tot;
        struct buf *dbp = bread(1, fdi.addrs[bidx]);
        memmove(out_buf + tot, dbp->data, m);
        brelse(dbp);
        tot += m;
    }
    out_buf[tot] = '\0';
    return (int)tot;
}
