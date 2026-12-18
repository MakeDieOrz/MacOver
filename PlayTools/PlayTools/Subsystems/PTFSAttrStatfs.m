//
//  PTFSAttrStatfs.m
//  PlayTools
//

#import "PTFSInternal.h"
#import "PTSystemSpooferInternal.h"

typedef struct {
    uint32_t bit;
    size_t sz;
} pt_attr_bit_size_t;

static void pt_attr_walk_group(uint32_t mask,
                               const pt_attr_bit_size_t *table,
                               size_t table_len,
                               uint64_t options,
                               BOOL is_common,
                               size_t *inout_off,
                               uint32_t target_bit,
                               BOOL is_target_group,
                               size_t rec_len,
                               size_t *out_found_off,
                               BOOL *out_found) {
    for (size_t i = 0; i < table_len; i++) {
        uint32_t bit = table[i].bit;
        if (is_target_group && bit == target_bit) {
            if ((mask & bit) != 0 && *inout_off + table[i].sz <= rec_len) {
                *out_found_off = *inout_off;
                *out_found = YES;
            }
            return;
        }
        if ((mask & bit) != 0) {
            size_t sz = table[i].sz;
            if (is_common && bit == 0x00100000U && (options & FSOPT_ATTR_CMN_EXTENDED) == 0) {
                sz = sizeof(attrreference_t);
            }
            *inout_off += sz;
        }
    }
}

typedef enum {
    PT_ATTR_GROUP_COMMON = 0,
    PT_ATTR_GROUP_VOL = 1,
    PT_ATTR_GROUP_DIR = 2,
    PT_ATTR_GROUP_FILE = 3,
    PT_ATTR_GROUP_FORK = 4,
} pt_attr_group_t;

static inline uint32_t pt_attr_effective_rec_len(const char *rec_ptr, size_t max_rec_cap, uint64_t options) {
    if (rec_ptr == NULL || max_rec_cap < sizeof(uint32_t)) {
        return 0;
    }
    uint32_t rec_len = *(const uint32_t *)rec_ptr;
    if (rec_len < sizeof(uint32_t)) {
        return 0;
    }
    if ((size_t)rec_len > max_rec_cap) {
        if ((options & FSOPT_REPORT_FULLSIZE) == 0) {
            return 0;
        }
        rec_len = (max_rec_cap > (size_t)UINT32_MAX) ? UINT32_MAX : (uint32_t)max_rec_cap;
    }
    return rec_len;
}

static size_t pt_attr_offset_in_record_ex(const struct attrlist *req,
                                            const char *rec_ptr,
                                            uint32_t rec_len,
                                            uint64_t options,
                                            int obj_is_dir,
                                            pt_attr_group_t target_group,
                                            uint32_t target_bit,
                                            BOOL *out_present) {
    *out_present = NO;
    if (req == NULL || rec_ptr == NULL || rec_len < sizeof(uint32_t)) {
        return 0;
    }
    size_t off = sizeof(uint32_t);
    uint32_t cmn_mask = req->commonattr;
    uint32_t vol_mask = req->volattr;
    uint32_t dir_mask = req->dirattr;
    uint32_t file_mask = req->fileattr;
    uint32_t fork_mask = req->forkattr;
    uint32_t valid_cmn_mask = cmn_mask;
    uint32_t valid_vol_mask = vol_mask;
    uint32_t valid_dir_mask = dir_mask;
    uint32_t valid_file_mask = file_mask;
    uint32_t valid_fork_mask = fork_mask;
    BOOL has_returned_attrs = ((req->commonattr & ATTR_CMN_RETURNED_ATTRS) != 0);
    if (has_returned_attrs) {
        if (off + sizeof(attribute_set_t) > rec_len) {
            return 0;
        }
        const attribute_set_t *ret_attrs = (const attribute_set_t *)(rec_ptr + off);
        valid_cmn_mask = ret_attrs->commonattr;
        valid_vol_mask = ret_attrs->volattr;
        valid_dir_mask = ret_attrs->dirattr;
        valid_file_mask = ret_attrs->fileattr;
        valid_fork_mask = ret_attrs->forkattr;
        if ((options & FSOPT_PACK_INVAL_ATTRS) == 0) {
            cmn_mask = valid_cmn_mask;
            vol_mask = valid_vol_mask;
            dir_mask = valid_dir_mask;
            file_mask = valid_file_mask;
            fork_mask = valid_fork_mask;
        }
        off += sizeof(attribute_set_t);
    }
    cmn_mask &= ~(uint32_t)ATTR_CMN_RETURNED_ATTRS;
    vol_mask &= ~(uint32_t)ATTR_VOL_INFO;
    valid_cmn_mask &= ~(uint32_t)ATTR_CMN_RETURNED_ATTRS;
    valid_vol_mask &= ~(uint32_t)ATTR_VOL_INFO;

    uint32_t target_mask = 0;
    switch (target_group) {
        case PT_ATTR_GROUP_COMMON: target_mask = valid_cmn_mask; break;
        case PT_ATTR_GROUP_VOL:    target_mask = valid_vol_mask; break;
        case PT_ATTR_GROUP_DIR:    target_mask = valid_dir_mask; break;
        case PT_ATTR_GROUP_FILE:   target_mask = valid_file_mask; break;
        case PT_ATTR_GROUP_FORK:
            if ((options & FSOPT_ATTR_CMN_EXTENDED) == 0) {
                return 0;
            }
            target_mask = valid_fork_mask;
            break;
    }
    if ((target_mask & target_bit) == 0) {
        return 0;
    }

    static const pt_attr_bit_size_t kCmnLayout[] = {
        { ATTR_CMN_ERROR,              sizeof(uint32_t) },
        { ATTR_CMN_NAME,               sizeof(attrreference_t) },
        { ATTR_CMN_DEVID,              sizeof(dev_t) },
        { ATTR_CMN_FSID,               sizeof(fsid_t) },
        { ATTR_CMN_OBJTYPE,            sizeof(fsobj_type_t) },
        { ATTR_CMN_OBJTAG,             sizeof(fsobj_tag_t) },
        { ATTR_CMN_OBJID,              sizeof(fsobj_id_t) },
        { ATTR_CMN_OBJPERMANENTID,     sizeof(fsobj_id_t) },
        { ATTR_CMN_PAROBJID,           sizeof(fsobj_id_t) },
        { ATTR_CMN_SCRIPT,             sizeof(text_encoding_t) },
        { ATTR_CMN_CRTIME,             sizeof(struct timespec) },
        { ATTR_CMN_MODTIME,            sizeof(struct timespec) },
        { ATTR_CMN_CHGTIME,            sizeof(struct timespec) },
        { ATTR_CMN_ACCTIME,            sizeof(struct timespec) },
        { ATTR_CMN_BKUPTIME,           sizeof(struct timespec) },
        { ATTR_CMN_FNDRINFO,           32 },
        { ATTR_CMN_OWNERID,            sizeof(uid_t) },
        { ATTR_CMN_GRPID,              sizeof(gid_t) },
        { ATTR_CMN_ACCESSMASK,         sizeof(uint32_t) },
        { ATTR_CMN_FLAGS,              sizeof(uint32_t) },
        { ATTR_CMN_GEN_COUNT,          sizeof(uint32_t) },
        { ATTR_CMN_DOCUMENT_ID,        sizeof(uint32_t) },
        { ATTR_CMN_USERACCESS,         sizeof(uint32_t) },
        { ATTR_CMN_EXTENDED_SECURITY,  sizeof(attrreference_t) },
        { ATTR_CMN_UUID,               sizeof(guid_t) },
        { ATTR_CMN_GRPUUID,            sizeof(guid_t) },
        { ATTR_CMN_FILEID,             sizeof(uint64_t) },
        { ATTR_CMN_PARENTID,           sizeof(uint64_t) },
        { ATTR_CMN_FULLPATH,           sizeof(attrreference_t) },
        { ATTR_CMN_ADDEDTIME,          sizeof(struct timespec) },
        { ATTR_CMN_DATA_PROTECT_FLAGS, sizeof(uint32_t) },
    };
    static const pt_attr_bit_size_t kVolLayout[] = {
        { ATTR_VOL_FSTYPE,           sizeof(uint32_t) },
        { ATTR_VOL_SIGNATURE,        sizeof(uint32_t) },
        { ATTR_VOL_SIZE,             sizeof(off_t) },
        { ATTR_VOL_SPACEFREE,        sizeof(off_t) },
        { ATTR_VOL_SPACEAVAIL,       sizeof(off_t) },
        { ATTR_VOL_SPACEUSED,        sizeof(off_t) },
        { ATTR_VOL_MINALLOCATION,    sizeof(off_t) },
        { ATTR_VOL_ALLOCATIONCLUMP,  sizeof(off_t) },
        { ATTR_VOL_IOBLOCKSIZE,      sizeof(uint32_t) },
        { ATTR_VOL_OBJCOUNT,         sizeof(uint32_t) },
        { ATTR_VOL_FILECOUNT,        sizeof(uint32_t) },
        { ATTR_VOL_DIRCOUNT,         sizeof(uint32_t) },
        { ATTR_VOL_MAXOBJCOUNT,      sizeof(uint32_t) },
        { ATTR_VOL_MOUNTPOINT,       sizeof(attrreference_t) },
        { ATTR_VOL_NAME,             sizeof(attrreference_t) },
        { ATTR_VOL_MOUNTFLAGS,       sizeof(uint32_t) },
        { ATTR_VOL_MOUNTEDDEVICE,    sizeof(attrreference_t) },
        { ATTR_VOL_ENCODINGSUSED,    sizeof(uint64_t) },
        { ATTR_VOL_CAPABILITIES,     sizeof(vol_capabilities_attr_t) },
        { ATTR_VOL_UUID,             sizeof(uuid_t) },
        { ATTR_VOL_MOUNTEXTFLAGS,    sizeof(uint32_t) },
        { ATTR_VOL_QUOTA_SIZE,       sizeof(off_t) },
        { ATTR_VOL_RESERVED_SIZE,    sizeof(off_t) },
        { ATTR_VOL_ATTRIBUTES,       sizeof(vol_attributes_attr_t) },
        { ATTR_VOL_FSTYPENAME,       sizeof(attrreference_t) },
        { ATTR_VOL_FSSUBTYPE,        sizeof(uint32_t) },
        { ATTR_VOL_OWNER,            sizeof(uid_t) },
    };
    static const pt_attr_bit_size_t kDirLayout[] = {
        { ATTR_DIR_LINKCOUNT,   sizeof(uint32_t) },
        { ATTR_DIR_ENTRYCOUNT,  sizeof(uint32_t) },
        { ATTR_DIR_MOUNTSTATUS, sizeof(uint32_t) },
        { ATTR_DIR_ALLOCSIZE,   sizeof(off_t) },
        { ATTR_DIR_IOBLOCKSIZE, sizeof(uint32_t) },
        { ATTR_DIR_DATALENGTH,  sizeof(off_t) },
    };
    static const pt_attr_bit_size_t kFileLayout[] = {
        { ATTR_FILE_LINKCOUNT,     sizeof(uint32_t) },
        { ATTR_FILE_TOTALSIZE,     sizeof(off_t) },
        { ATTR_FILE_ALLOCSIZE,     sizeof(off_t) },
        { ATTR_FILE_IOBLOCKSIZE,   sizeof(uint32_t) },
        { ATTR_FILE_CLUMPSIZE,     sizeof(uint32_t) },
        { ATTR_FILE_DEVTYPE,       sizeof(uint32_t) },
        { ATTR_FILE_FILETYPE,      sizeof(uint32_t) },
        { ATTR_FILE_FORKCOUNT,     sizeof(uint32_t) },
        { ATTR_FILE_FORKLIST,      sizeof(attrreference_t) },
        { ATTR_FILE_DATALENGTH,    sizeof(off_t) },
        { ATTR_FILE_DATAALLOCSIZE, sizeof(off_t) },
        { ATTR_FILE_DATAEXTENTS,   sizeof(extentrecord) },
        { ATTR_FILE_RSRCLENGTH,    sizeof(off_t) },
        { ATTR_FILE_RSRCALLOCSIZE, sizeof(off_t) },
        { ATTR_FILE_RSRCEXTENTS,   sizeof(extentrecord) },
    };
    static const pt_attr_bit_size_t kForkLayout[] = {
        { ATTR_CMNEXT_RELPATH,        sizeof(attrreference_t) },
        { ATTR_CMNEXT_PRIVATESIZE,    sizeof(off_t) },
        { ATTR_CMNEXT_LINKID,         sizeof(uint64_t) },
        { ATTR_CMNEXT_NOFIRMLINKPATH, sizeof(attrreference_t) },
    };

    size_t found_off = 0;
    BOOL found = NO;
    pt_attr_walk_group(cmn_mask, kCmnLayout, sizeof(kCmnLayout) / sizeof(kCmnLayout[0]),
                       options, YES, &off, target_bit, target_group == PT_ATTR_GROUP_COMMON,
                       rec_len, &found_off, &found);
    if (target_group == PT_ATTR_GROUP_COMMON) {
        *out_present = found;
        return found_off;
    }
    if (vol_mask != 0) {
        pt_attr_walk_group(vol_mask, kVolLayout, sizeof(kVolLayout) / sizeof(kVolLayout[0]),
                           options, NO, &off, target_bit, target_group == PT_ATTR_GROUP_VOL,
                           rec_len, &found_off, &found);
    }
    if (target_group == PT_ATTR_GROUP_VOL) {
        *out_present = found;
        return found_off;
    }
    if (!has_returned_attrs && (dir_mask != 0 || file_mask != 0)) {
        int eff_is_dir = obj_is_dir;
        if (eff_is_dir < 0 && (valid_cmn_mask & ATTR_CMN_OBJTYPE) != 0) {
            size_t type_off = sizeof(uint32_t);
            BOOL type_found = NO;
            size_t dummy_off = 0;
            pt_attr_walk_group(cmn_mask, kCmnLayout, sizeof(kCmnLayout) / sizeof(kCmnLayout[0]),
                               options, YES, &type_off, ATTR_CMN_OBJTYPE, YES,
                               rec_len, &dummy_off, &type_found);
            if (type_found && dummy_off + sizeof(fsobj_type_t) <= rec_len) {
                fsobj_type_t ot = 0;
                memcpy(&ot, rec_ptr + dummy_off, sizeof(ot));
                if (ot == VDIR) {
                    eff_is_dir = 1;
                } else if (ot != 0) {
                    eff_is_dir = 0;
                }
            }
        }
        if (eff_is_dir == 1) {
            file_mask = 0;
        } else if (eff_is_dir == 0) {
            dir_mask = 0;
        } else if (target_group >= PT_ATTR_GROUP_DIR) {
            *out_present = NO;
            return 0;
        }
    }
    pt_attr_walk_group(dir_mask, kDirLayout, sizeof(kDirLayout) / sizeof(kDirLayout[0]),
                       options, NO, &off, target_bit, target_group == PT_ATTR_GROUP_DIR,
                       rec_len, &found_off, &found);
    if (target_group == PT_ATTR_GROUP_DIR) {
        *out_present = found;
        return found_off;
    }
    pt_attr_walk_group(file_mask, kFileLayout, sizeof(kFileLayout) / sizeof(kFileLayout[0]),
                       options, NO, &off, target_bit, target_group == PT_ATTR_GROUP_FILE,
                       rec_len, &found_off, &found);
    if (target_group == PT_ATTR_GROUP_FILE) {
        *out_present = found;
        return found_off;
    }
    if ((options & FSOPT_ATTR_CMN_EXTENDED) != 0) {
        pt_attr_walk_group(fork_mask, kForkLayout, sizeof(kForkLayout) / sizeof(kForkLayout[0]),
                           options, NO, &off, target_bit, target_group == PT_ATTR_GROUP_FORK,
                           rec_len, &found_off, &found);
    }
    *out_present = found;
    return found_off;
}

static size_t pt_attr_offset_in_record(const struct attrlist *req,
                                        const char *rec_ptr,
                                        uint32_t rec_len,
                                        uint64_t options,
                                        pt_attr_group_t target_group,
                                        uint32_t target_bit,
                                        BOOL *out_present) {
    return pt_attr_offset_in_record_ex(req, rec_ptr, rec_len, options, -1, target_group, target_bit, out_present);
}

static size_t pt_attr_cmn_offset_in_record(const struct attrlist *req,
                                            const char *rec_ptr,
                                            uint32_t rec_len,
                                            uint64_t options,
                                            uint32_t target_bit,
                                            BOOL *out_present) {
    return pt_attr_offset_in_record(req, rec_ptr, rec_len, options,
                                    PT_ATTR_GROUP_COMMON, target_bit, out_present);
}

static const char *pt_host_root_mntfromname(void) {
    static char s_root_dev[MFSTYPENAMELEN + MAXPATHLEN];
    static dispatch_once_t s_once;
    dispatch_once(&s_once, ^{
        struct statfs st;
        if (statfs("/", &st) == 0) {
            strlcpy(s_root_dev, st.f_mntfromname, sizeof(s_root_dev));
        }
    });
    return s_root_dev;
}

static const char *pt_host_root_vol_name(void) {
    static char s_root_vol[NAME_MAX + 1];
    static dispatch_once_t s_once;
    dispatch_once(&s_once, ^{
        struct attrlist al;
        memset(&al, 0, sizeof(al));
        al.bitmapcount = ATTR_BIT_MAP_COUNT;
        al.volattr = ATTR_VOL_INFO | ATTR_VOL_NAME;
        struct {
            uint32_t length;
            attrreference_t name_ref;
            char name_buf[NAME_MAX + 1];
        } __attribute__((packed)) vbuf;
        memset(&vbuf, 0, sizeof(vbuf));
        if (getattrlist("/", &al, &vbuf, sizeof(vbuf), 0) == 0 &&
            vbuf.name_ref.attr_dataoffset > 0 &&
            vbuf.name_ref.attr_length > 0) {
            uintptr_t start = (uintptr_t)&vbuf.name_ref + (uintptr_t)vbuf.name_ref.attr_dataoffset;
            uintptr_t end = (uintptr_t)&vbuf + sizeof(vbuf);
            if (start >= (uintptr_t)&vbuf && start < end) {
                size_t avail = (size_t)(end - start);
                size_t n = (vbuf.name_ref.attr_length < avail) ? (size_t)vbuf.name_ref.attr_length : avail;
                if (n >= sizeof(s_root_vol)) {
                    n = sizeof(s_root_vol) - 1U;
                }
                memcpy(s_root_vol, (const void *)start, n);
                s_root_vol[n] = '\0';
            }
        }
    });
    return s_root_vol;
}

static BOOL pt_dev_matches_root_volume(const char *dev, const char *root_dev) {
    if (dev == NULL || dev[0] == '\0' || root_dev == NULL || root_dev[0] == '\0') {
        return NO;
    }
    if (strcmp(dev, root_dev) == 0) {
        return YES;
    }
    const char *at = strchr(root_dev, '@');
    if (at != NULL) {
        size_t base_len = (size_t)(at - root_dev);
        if (base_len > 0 && strncmp(dev, root_dev, base_len) == 0 &&
            (dev[base_len] == '\0' || dev[base_len] == '@')) {
            return YES;
        }
    }
    return NO;
}

static void pt_zero_attr_ref_str(attrreference_t *ref, uintptr_t str_start, size_t avail_str) {
    if (avail_str == 0) {
        return;
    }
    size_t old_len = (size_t)ref->attr_length;
    if (old_len > avail_str) {
        old_len = avail_str;
    }
    if (old_len > 0) {
        memset((void *)str_start, 0, old_len);
    } else {
        *(char *)str_start = '\0';
    }
    ref->attr_length = 1;
}

static BOOL pt_try_write_attr_ref_inline(attrreference_t *ref,
                                         uintptr_t str_start,
                                         size_t avail_str,
                                         size_t old_len,
                                         const char *str,
                                         size_t slen) {
    if (slen <= (size_t)ref->attr_length && slen <= avail_str) {
        memcpy((void *)str_start, str, slen);
        if (old_len > slen) {
            memset((uint8_t *)str_start + slen, 0, old_len - slen);
        }
        ref->attr_length = (uint32_t)slen;
        return YES;
    }
    return NO;
}

static void pt_write_attr_ref_replacement(char *rec_ptr,
                                          size_t max_rec_cap,
                                          attrreference_t *ref,
                                          uintptr_t str_start,
                                          size_t avail_str,
                                          BOOL can_grow_record,
                                          const char *replacement,
                                          BOOL is_mountpoint) {
    if (replacement == NULL) {
        return;
    }
    uint32_t rec_len = *(uint32_t *)rec_ptr;
    size_t old_len = (size_t)ref->attr_length;
    if (old_len > avail_str) {
        old_len = avail_str;
    }
    size_t vlen = strlen(replacement) + 1U;
    if (pt_try_write_attr_ref_inline(ref, str_start, avail_str, old_len, replacement, vlen)) {
        return;
    }
    if (can_grow_record && (size_t)rec_len <= max_rec_cap) {
        size_t padded = (vlen + 3U) & ~3U;
        if ((size_t)rec_len + padded <= max_rec_cap) {
            if (old_len > 0) {
                memset((void *)str_start, 0, old_len);
            }
            char *dst = rec_ptr + rec_len;
            memset(dst, 0, padded);
            memcpy(dst, replacement, vlen);
            ref->attr_dataoffset = (int32_t)(dst - (char *)ref);
            ref->attr_length = (uint32_t)vlen;
            *(uint32_t *)rec_ptr = rec_len + (uint32_t)padded;
            return;
        }
    }
    if (!is_mountpoint && strncmp(replacement, "/private/var/", 13) == 0) {
        const char *short_virt = replacement + 8;
        if (pt_try_write_attr_ref_inline(ref, str_start, avail_str, old_len, short_virt, strlen(short_virt) + 1U)) {
            return;
        }
    }
    if (is_mountpoint && pt_try_write_attr_ref_inline(ref, str_start, avail_str, old_len, "/", 2U)) {
        return;
    }
    if (strncmp(replacement, "/dev/disk0s1", 12) == 0) {
        static const char kShortDev[] = "/dev/disk0s1";
        if (pt_try_write_attr_ref_inline(ref, str_start, avail_str, old_len, kShortDev, sizeof(kShortDev))) {
            return;
        }
    }
    pt_zero_attr_ref_str(ref, str_start, avail_str);
}

static void pt_sanitize_attr_path_ref(const struct attrlist *alist,
                                      char *rec_ptr,
                                      size_t max_rec_cap,
                                      uint64_t options,
                                      BOOL can_grow_record,
                                      pt_attr_group_t group,
                                      uint32_t bit,
                                      BOOL is_mountpoint,
                                      const char *override_path,
                                      BOOL allow_user_cmn_name,
                                      const void *caller) {
    uint32_t rec_len = pt_attr_effective_rec_len(rec_ptr, max_rec_cap, options);
    if (rec_len < sizeof(uint32_t)) {
        return;
    }
    BOOL has_attr = NO;
    size_t attr_off = pt_attr_offset_in_record(alist, rec_ptr, rec_len, options, group, bit, &has_attr);
    if (!has_attr || attr_off + sizeof(attrreference_t) > rec_len) {
        return;
    }
    attrreference_t *ref = (attrreference_t *)(rec_ptr + attr_off);
    if (ref->attr_dataoffset <= 0 || ref->attr_length == 0) {
        return;
    }
    uintptr_t str_start = (uintptr_t)ref + (uintptr_t)ref->attr_dataoffset;
    uintptr_t rec_end = (uintptr_t)rec_ptr + (uintptr_t)rec_len;
    if (str_start < (uintptr_t)rec_ptr || str_start >= rec_end) {
        return;
    }
    size_t avail_str = (size_t)(rec_end - str_start);
    if (override_path != NULL) {
        pt_write_attr_ref_replacement(rec_ptr, max_rec_cap, ref, str_start, avail_str,
                                      can_grow_record, override_path, is_mountpoint);
        return;
    }
    char orig_copy[PATH_MAX];
    size_t copy_n = (ref->attr_length < avail_str) ? (size_t)ref->attr_length : avail_str;
    if (copy_n >= sizeof(orig_copy)) {
        copy_n = sizeof(orig_copy) - 1;
    }
    memcpy(orig_copy, (const void *)str_start, copy_n);
    orig_copy[copy_n] = '\0';

    if (group == PT_ATTR_GROUP_VOL && bit == ATTR_VOL_NAME) {
        const char *root_vol = pt_host_root_vol_name();
        BOOL is_root_vol = (strcmp(orig_copy, "System") == 0 ||
                            (root_vol[0] != '\0' && strcmp(orig_copy, root_vol) == 0));
        if (!is_root_vol && (alist->volattr & ATTR_VOL_MOUNTPOINT) != 0) {
            BOOL has_mp = NO;
            size_t mp_off = pt_attr_offset_in_record(alist, rec_ptr, rec_len, options,
                                                     PT_ATTR_GROUP_VOL, ATTR_VOL_MOUNTPOINT, &has_mp);
            if (has_mp && mp_off + sizeof(attrreference_t) <= rec_len) {
                const attrreference_t *mpref = (const attrreference_t *)(rec_ptr + mp_off);
                uintptr_t mp_start = (uintptr_t)mpref + (uintptr_t)mpref->attr_dataoffset;
                if (mpref->attr_dataoffset > 0 && mp_start >= (uintptr_t)rec_ptr && mp_start + 2U <= rec_end) {
                    const char *mp_s = (const char *)mp_start;
                    if (mp_s[0] == '/' && mp_s[1] == '\0') {
                        is_root_vol = YES;
                    }
                }
            }
        }
        const char *vol_name = is_root_vol ? "System" : "Data";
        if (strcmp(orig_copy, vol_name) != 0) {
            pt_write_attr_ref_replacement(rec_ptr, max_rec_cap, ref, str_start, avail_str,
                                          can_grow_record, vol_name, NO);
        }
        return;
    }

    if (group == PT_ATTR_GROUP_VOL && bit == ATTR_VOL_MOUNTEDDEVICE) {
        const char *root_dev = pt_host_root_mntfromname();
        const char *dev_name = pt_dev_matches_root_volume(orig_copy, root_dev)
            ? "/dev/disk0s1s1"
            : "/dev/disk0s1s2";
        if (strcmp(orig_copy, dev_name) != 0) {
            pt_write_attr_ref_replacement(rec_ptr, max_rec_cap, ref, str_start, avail_str,
                                          can_grow_record, dev_name, NO);
        }
        return;
    }

    if (is_mountpoint) {
        if (strcmp(orig_copy, "/System/Volumes/Data") == 0 ||
            strncmp(orig_copy, "/Volumes/", 9) == 0 ||
            strncmp(orig_copy, "/Users/", 7) == 0) {
            pt_write_attr_ref_replacement(rec_ptr, max_rec_cap, ref, str_start, avail_str,
                                          can_grow_record, "/private/var", YES);
        } else if (strncmp(orig_copy, "/System/Volumes/Data/", 21) == 0) {
            pt_write_attr_ref_replacement(rec_ptr, max_rec_cap, ref, str_start, avail_str,
                                          can_grow_record, orig_copy + 20, YES);
        }
        return;
    }

    if (group == PT_ATTR_GROUP_COMMON && bit == ATTR_CMN_NAME) {
        const char *user_root = pt_get_host_user_root_cstr();
        const char *host_user = (user_root != NULL && strncmp(user_root, "/Users/", 7) == 0) ? (user_root + 7) : NULL;
        if ((!allow_user_cmn_name && pt_is_hidden_dirent_name(orig_copy)) ||
            (host_user != NULL && host_user[0] != '\0' && strcmp(orig_copy, host_user) == 0)) {
            pt_write_attr_ref_replacement(rec_ptr, max_rec_cap, ref, str_start, avail_str,
                                          can_grow_record, "mobile", NO);
        }
        return;
    }

    if (group == PT_ATTR_GROUP_FORK && bit == ATTR_CMNEXT_RELPATH) {
        char with_slash[PATH_MAX];
        const char *probe = orig_copy;
        if (orig_copy[0] != '/') {
            snprintf(with_slash, sizeof(with_slash), "/%s", orig_copy);
            probe = with_slash;
        }
        if (pt_is_sensitive_host_fd_path(probe, caller)) {
            pt_zero_attr_ref_str(ref, str_start, avail_str);
            return;
        }
        char vout[PATH_MAX];
        const char *virt = pt_virtualize_path_for_app(probe, vout, sizeof(vout), YES);
        if (virt != NULL && virt != probe) {
            const char *rel_virt = (virt[0] == '/') ? (virt + 1) : virt;
            pt_write_attr_ref_replacement(rec_ptr, max_rec_cap, ref, str_start, avail_str,
                                          can_grow_record, rel_virt, NO);
        }
        return;
    }

    if (pt_is_sensitive_host_fd_path(orig_copy, caller)) {
        pt_zero_attr_ref_str(ref, str_start, avail_str);
        return;
    }
    char vout[PATH_MAX];
    const char *virt = pt_virtualize_path_for_app(orig_copy, vout, sizeof(vout), YES);
    if (virt != NULL && virt != orig_copy) {
        pt_write_attr_ref_replacement(rec_ptr, max_rec_cap, ref, str_start, avail_str,
                                      can_grow_record, virt, NO);
    }
}

static char *pt_attr_locate_field(const struct attrlist *alist,
                                  char *rec_ptr,
                                  uint32_t rec_len,
                                  uint64_t options,
                                  pt_attr_group_t group,
                                  uint32_t bit,
                                  size_t field_size) {
    BOOL present = NO;
    size_t off = pt_attr_offset_in_record(alist, rec_ptr, rec_len, options, group, bit, &present);
    return (present && off + field_size <= rec_len) ? (rec_ptr + off) : NULL;
}

static void pt_sanitize_attr_scalars_in_record(const struct attrlist *alist,
                                               char *rec_ptr,
                                               size_t max_rec_cap,
                                               uint64_t options,
                                               int fd_for_dp,
                                               const char *path_for_dp,
                                               BOOL is_synth_sysver,
                                               const char *ancestor_path) {
    if (alist == NULL || rec_ptr == NULL || max_rec_cap < sizeof(uint32_t) || !pt_is_bypass_enabled()) {
        return;
    }
    uint32_t rec_len = pt_attr_effective_rec_len(rec_ptr, max_rec_cap, options);
    if (rec_len < sizeof(uint32_t)) {
        return;
    }
    uint64_t anc_ino = 0;
    uid_t anc_uid = 501U;
    gid_t anc_gid = 501U;
    uint32_t anc_ec = 1U;
    if (ancestor_path != NULL) {
        pt_virtual_ancestor_meta(ancestor_path, &anc_ino, &anc_uid, &anc_gid, &anc_ec);
        if ((alist->commonattr & ATTR_CMN_FILEID) != 0) {
            char *p = pt_attr_locate_field(alist, rec_ptr, rec_len, options, PT_ATTR_GROUP_COMMON, ATTR_CMN_FILEID, sizeof(uint64_t));
            if (p != NULL) {
                memcpy(p, &anc_ino, sizeof(anc_ino));
            }
        }
        if ((alist->commonattr & ATTR_CMN_OBJID) != 0) {
            char *p = pt_attr_locate_field(alist, rec_ptr, rec_len, options, PT_ATTR_GROUP_COMMON, ATTR_CMN_OBJID, sizeof(fsobj_id_t));
            if (p != NULL) {
                fsobj_id_t oid = {
                    .fid_objno = (uint32_t)(anc_ino & 0xFFFFFFFFULL),
                    .fid_generation = (uint32_t)((anc_ino >> 32) & 0xFFFFFFFFULL),
                };
                memcpy(p, &oid, sizeof(oid));
            }
        }
        if ((alist->commonattr & ATTR_CMN_OBJPERMANENTID) != 0) {
            char *p = pt_attr_locate_field(alist, rec_ptr, rec_len, options, PT_ATTR_GROUP_COMMON, ATTR_CMN_OBJPERMANENTID, sizeof(fsobj_id_t));
            if (p != NULL) {
                fsobj_id_t oid = {
                    .fid_objno = (uint32_t)(anc_ino & 0xFFFFFFFFULL),
                    .fid_generation = (uint32_t)((anc_ino >> 32) & 0xFFFFFFFFULL),
                };
                memcpy(p, &oid, sizeof(oid));
            }
        }
        if ((alist->commonattr & ATTR_CMN_ACCESSMASK) != 0) {
            char *p = pt_attr_locate_field(alist, rec_ptr, rec_len, options, PT_ATTR_GROUP_COMMON, ATTR_CMN_ACCESSMASK, sizeof(uint32_t));
            if (p != NULL) {
                uint32_t mode = 0;
                memcpy(&mode, p, sizeof(mode));
                mode = (mode & ~(uint32_t)0777U) | 0555U;
                memcpy(p, &mode, sizeof(mode));
            }
        }
        if ((alist->commonattr & ATTR_CMN_USERACCESS) != 0) {
            char *p = pt_attr_locate_field(alist, rec_ptr, rec_len, options, PT_ATTR_GROUP_COMMON, ATTR_CMN_USERACCESS, sizeof(uint32_t));
            if (p != NULL) {
                uint32_t ua = (uint32_t)(R_OK | X_OK);
                memcpy(p, &ua, sizeof(ua));
            }
        }
        if ((alist->dirattr & ATTR_DIR_ENTRYCOUNT) != 0) {
            char *p = pt_attr_locate_field(alist, rec_ptr, rec_len, options, PT_ATTR_GROUP_DIR, ATTR_DIR_ENTRYCOUNT, sizeof(uint32_t));
            if (p != NULL) {
                memcpy(p, &anc_ec, sizeof(anc_ec));
            }
        }
        if ((alist->dirattr & ATTR_DIR_LINKCOUNT) != 0) {
            char *p = pt_attr_locate_field(alist, rec_ptr, rec_len, options, PT_ATTR_GROUP_DIR, ATTR_DIR_LINKCOUNT, sizeof(uint32_t));
            if (p != NULL) {
                uint32_t lc = 2U + anc_ec;
                memcpy(p, &lc, sizeof(lc));
            }
        }
    }
    if ((alist->commonattr & ATTR_CMN_OWNERID) != 0) {
        char *p = pt_attr_locate_field(alist, rec_ptr, rec_len, options, PT_ATTR_GROUP_COMMON, ATTR_CMN_OWNERID, sizeof(uid_t));
        if (p != NULL) {
            uid_t u = 0;
            memcpy(&u, p, sizeof(u));
            uid_t mapped = (ancestor_path != NULL) ? anc_uid : (is_synth_sysver ? 0U : pt_map_spoofed_uid(u));
            if (mapped != u) {
                memcpy(p, &mapped, sizeof(mapped));
            }
        }
    }
    if ((alist->commonattr & ATTR_CMN_GRPID) != 0) {
        char *p = pt_attr_locate_field(alist, rec_ptr, rec_len, options, PT_ATTR_GROUP_COMMON, ATTR_CMN_GRPID, sizeof(gid_t));
        if (p != NULL) {
            gid_t g = 0;
            memcpy(&g, p, sizeof(g));
            gid_t mapped = (ancestor_path != NULL) ? anc_gid : (is_synth_sysver ? 0U : ((g == 20U) ? 501U : g));
            if (mapped != g) {
                memcpy(p, &mapped, sizeof(mapped));
            }
        }
    }
    if ((alist->commonattr & ATTR_CMN_FLAGS) != 0) {
        char *p = pt_attr_locate_field(alist, rec_ptr, rec_len, options, PT_ATTR_GROUP_COMMON, ATTR_CMN_FLAGS, sizeof(uint32_t));
        if (p != NULL) {
            uint32_t fl = 0;
            memcpy(&fl, p, sizeof(fl));
#ifdef SF_RESTRICTED
            fl &= ~(uint32_t)SF_RESTRICTED;
#endif
#ifdef SF_FIRMLINK
            fl &= ~(uint32_t)SF_FIRMLINK;
#endif
            memcpy(p, &fl, sizeof(fl));
        }
    }
    if ((alist->commonattr & ATTR_CMN_FNDRINFO) != 0) {
        char *p = pt_attr_locate_field(alist, rec_ptr, rec_len, options, PT_ATTR_GROUP_COMMON, ATTR_CMN_FNDRINFO, 32U);
        if (p != NULL) {
            memset(p, 0, 32U);
        }
    }
    if ((alist->commonattr & ATTR_CMN_DATA_PROTECT_FLAGS) != 0) {
        char *p = pt_attr_locate_field(alist, rec_ptr, rec_len, options, PT_ATTR_GROUP_COMMON, ATTR_CMN_DATA_PROTECT_FLAGS, sizeof(uint32_t));
        if (p != NULL) {
            uint32_t dp = 0;
            memcpy(&dp, p, sizeof(dp));
            int recorded = 0;
            if (fd_for_dp >= 0) {
                recorded = pt_lookup_fd_dpclass(fd_for_dp);
            } else if (path_for_dp != NULL && path_for_dp[0] != '\0') {
                struct stat st;
                int saved_errno = errno;
                if (((options & FSOPT_NOFOLLOW) ? lstat(path_for_dp, &st) : stat(path_for_dp, &st)) == 0) {
                    recorded = pt_lookup_stat_dpclass(st.st_dev, st.st_ino);
                }
                errno = saved_errno;
            }
            if (recorded > 0) {
                dp = (uint32_t)recorded;
                memcpy(p, &dp, sizeof(dp));
            } else if (dp == 0U) {
                dp = 3U;
                memcpy(p, &dp, sizeof(dp));
            }
        }
    }
#ifdef MNT_DONTBROWSE
    if ((alist->volattr & ATTR_VOL_MOUNTFLAGS) != 0) {
        char *p = pt_attr_locate_field(alist, rec_ptr, rec_len, options, PT_ATTR_GROUP_VOL, ATTR_VOL_MOUNTFLAGS, sizeof(uint32_t));
        if (p != NULL) {
            uint32_t mf = 0;
            memcpy(&mf, p, sizeof(mf));
            mf &= ~(uint32_t)MNT_DONTBROWSE;
            memcpy(p, &mf, sizeof(mf));
        }
    }
#endif
    if ((alist->volattr & ATTR_VOL_OWNER) != 0) {
        char *p = pt_attr_locate_field(alist, rec_ptr, rec_len, options, PT_ATTR_GROUP_VOL, ATTR_VOL_OWNER, sizeof(uid_t));
        if (p != NULL) {
            uid_t u = 0;
            memcpy(&u, p, sizeof(u));
            uid_t mapped = pt_map_spoofed_uid(u);
            if (mapped != u) {
                memcpy(p, &mapped, sizeof(mapped));
            }
        }
    }
#ifdef VOL_CAP_FMT_CASE_SENSITIVE
    if ((alist->volattr & ATTR_VOL_CAPABILITIES) != 0) {
        char *p = pt_attr_locate_field(alist, rec_ptr, rec_len, options, PT_ATTR_GROUP_VOL, ATTR_VOL_CAPABILITIES, sizeof(vol_capabilities_attr_t));
        if (p != NULL) {
            vol_capabilities_attr_t caps;
            memcpy(&caps, p, sizeof(caps));
            caps.capabilities[VOL_CAPABILITIES_FORMAT] |= VOL_CAP_FMT_CASE_SENSITIVE;
            caps.valid[VOL_CAPABILITIES_FORMAT] |= VOL_CAP_FMT_CASE_SENSITIVE;
            memcpy(p, &caps, sizeof(caps));
        }
    }
#endif
}

static const char *pt_attr_override_for_field(pt_attr_group_t group,
                                              uint32_t bit,
                                              BOOL is_synth_sysver,
                                              const char *ancestor_path,
                                              char anc_rel_buf[PATH_MAX],
                                              const char **out_name_buf) {
    (void)out_name_buf;
    if (ancestor_path != NULL) {
        if (group == PT_ATTR_GROUP_COMMON && bit == ATTR_CMN_NAME) {
            const char *base = strrchr(ancestor_path, '/');
            return (base != NULL && base[1] != '\0') ? (base + 1) : "/";
        }
        if (group == PT_ATTR_GROUP_COMMON && bit == ATTR_CMN_FULLPATH) return ancestor_path;
        if (group == PT_ATTR_GROUP_VOL && bit == ATTR_VOL_MOUNTPOINT) return "/private/var";
        if (group == PT_ATTR_GROUP_VOL && bit == ATTR_VOL_NAME) return "Data";
        if (group == PT_ATTR_GROUP_VOL && bit == ATTR_VOL_MOUNTEDDEVICE) return "/dev/disk0s1s2";
        if (group == PT_ATTR_GROUP_FORK && bit == ATTR_CMNEXT_RELPATH) {
            strlcpy(anc_rel_buf, (ancestor_path[0] == '/') ? (ancestor_path + 1) : ancestor_path, PATH_MAX);
            return anc_rel_buf;
        }
        if (group == PT_ATTR_GROUP_FORK && bit == ATTR_CMNEXT_NOFIRMLINKPATH) return ancestor_path;
    } else if (is_synth_sysver) {
        if (group == PT_ATTR_GROUP_COMMON && bit == ATTR_CMN_NAME) return "SystemVersion.plist";
        if (group == PT_ATTR_GROUP_COMMON && bit == ATTR_CMN_FULLPATH) return "/System/Library/CoreServices/SystemVersion.plist";
        if (group == PT_ATTR_GROUP_VOL && bit == ATTR_VOL_MOUNTPOINT) return "/";
        if (group == PT_ATTR_GROUP_VOL && bit == ATTR_VOL_NAME) return "System";
        if (group == PT_ATTR_GROUP_VOL && bit == ATTR_VOL_MOUNTEDDEVICE) return "/dev/disk0s1s1";
        if (group == PT_ATTR_GROUP_FORK && bit == ATTR_CMNEXT_RELPATH) return "System/Library/CoreServices/SystemVersion.plist";
        if (group == PT_ATTR_GROUP_FORK && bit == ATTR_CMNEXT_NOFIRMLINKPATH) return "/System/Library/CoreServices/SystemVersion.plist";
    }
    return NULL;
}

static BOOL pt_compute_attr_ref_replacement(const struct attrlist *alist,
                                            const char *rec_ptr,
                                            uint32_t rec_len,
                                            uint64_t options,
                                            pt_attr_group_t group,
                                            uint32_t bit,
                                            const attrreference_t *ref,
                                            const char *override_path,
                                            BOOL allow_user_cmn_name,
                                            const void *caller,
                                            char out_buf[PATH_MAX],
                                            size_t *out_len) {
    if (override_path != NULL) {
        size_t len = strlcpy(out_buf, override_path, PATH_MAX);
        *out_len = (len < PATH_MAX) ? (len + 1U) : PATH_MAX;
        return YES;
    }
    uintptr_t str_start = (uintptr_t)ref + (uintptr_t)ref->attr_dataoffset;
    uintptr_t rec_end = (uintptr_t)rec_ptr + (uintptr_t)rec_len;
    if (ref->attr_dataoffset <= 0 || ref->attr_length == 0 ||
        str_start < (uintptr_t)rec_ptr || str_start >= rec_end) {
        return NO;
    }
    size_t avail_str = (size_t)(rec_end - str_start);
    char orig_copy[PATH_MAX];
    size_t copy_n = (ref->attr_length < avail_str) ? (size_t)ref->attr_length : avail_str;
    if (copy_n >= sizeof(orig_copy)) {
        copy_n = sizeof(orig_copy) - 1U;
    }
    memcpy(orig_copy, (const void *)str_start, copy_n);
    orig_copy[copy_n] = '\0';

    if (group == PT_ATTR_GROUP_VOL && bit == ATTR_VOL_NAME) {
        const char *root_vol = pt_host_root_vol_name();
        BOOL is_root_vol = (strcmp(orig_copy, "System") == 0 ||
                            (root_vol[0] != '\0' && strcmp(orig_copy, root_vol) == 0));
        if (!is_root_vol && (alist->volattr & ATTR_VOL_MOUNTPOINT) != 0) {
            BOOL has_mp = NO;
            size_t mp_off = pt_attr_offset_in_record(alist, rec_ptr, rec_len, options,
                                                     PT_ATTR_GROUP_VOL, ATTR_VOL_MOUNTPOINT, &has_mp);
            if (has_mp && mp_off + sizeof(attrreference_t) <= rec_len) {
                const attrreference_t *mpref = (const attrreference_t *)(rec_ptr + mp_off);
                uintptr_t mp_start = (uintptr_t)mpref + (uintptr_t)mpref->attr_dataoffset;
                if (mpref->attr_dataoffset > 0 && mp_start >= (uintptr_t)rec_ptr && mp_start + 2U <= rec_end) {
                    const char *mp_s = (const char *)mp_start;
                    if (mp_s[0] == '/' && mp_s[1] == '\0') {
                        is_root_vol = YES;
                    }
                }
            }
        }
        const char *vol_name = is_root_vol ? "System" : "Data";
        if (strcmp(orig_copy, vol_name) != 0) {
            *out_len = strlcpy(out_buf, vol_name, PATH_MAX) + 1U;
            return YES;
        }
        return NO;
    }
    if (group == PT_ATTR_GROUP_VOL && bit == ATTR_VOL_MOUNTEDDEVICE) {
        const char *root_dev = pt_host_root_mntfromname();
        const char *dev_name = pt_dev_matches_root_volume(orig_copy, root_dev)
            ? "/dev/disk0s1s1"
            : "/dev/disk0s1s2";
        if (strcmp(orig_copy, dev_name) != 0) {
            *out_len = strlcpy(out_buf, dev_name, PATH_MAX) + 1U;
            return YES;
        }
        return NO;
    }
    if (group == PT_ATTR_GROUP_VOL && bit == ATTR_VOL_MOUNTPOINT) {
        if (strcmp(orig_copy, "/System/Volumes/Data") == 0 ||
            strncmp(orig_copy, "/Volumes/", 9) == 0 ||
            strncmp(orig_copy, "/Users/", 7) == 0) {
            *out_len = strlcpy(out_buf, "/private/var", PATH_MAX) + 1U;
            return YES;
        } else if (strncmp(orig_copy, "/System/Volumes/Data/", 21) == 0) {
            size_t l = strlcpy(out_buf, orig_copy + 20, PATH_MAX);
            *out_len = (l < PATH_MAX) ? (l + 1U) : PATH_MAX;
            return YES;
        }
        return NO;
    }
    if (group == PT_ATTR_GROUP_COMMON && bit == ATTR_CMN_NAME) {
        const char *user_root = pt_get_host_user_root_cstr();
        const char *host_user = (user_root != NULL && strncmp(user_root, "/Users/", 7) == 0) ? (user_root + 7) : NULL;
        if ((!allow_user_cmn_name && pt_is_hidden_dirent_name(orig_copy)) ||
            (host_user != NULL && host_user[0] != '\0' && strcmp(orig_copy, host_user) == 0)) {
            *out_len = strlcpy(out_buf, "mobile", PATH_MAX) + 1U;
            return YES;
        }
        return NO;
    }
    if (group == PT_ATTR_GROUP_FORK && bit == ATTR_CMNEXT_RELPATH) {
        char with_slash[PATH_MAX];
        const char *probe = orig_copy;
        if (orig_copy[0] != '/') {
            snprintf(with_slash, sizeof(with_slash), "/%s", orig_copy);
            probe = with_slash;
        }
        if (pt_is_sensitive_host_fd_path(probe, caller)) {
            out_buf[0] = '\0';
            *out_len = 1U;
            return YES;
        }
        char vout[PATH_MAX];
        const char *virt = pt_virtualize_path_for_app(probe, vout, sizeof(vout), YES);
        if (virt != NULL && virt != probe) {
            const char *rel_virt = (virt[0] == '/') ? (virt + 1) : virt;
            size_t l = strlcpy(out_buf, rel_virt, PATH_MAX);
            *out_len = (l < PATH_MAX) ? (l + 1U) : PATH_MAX;
            return YES;
        }
        return NO;
    }
    if (group == PT_ATTR_GROUP_COMMON && bit == ATTR_CMN_FULLPATH) {
        if (pt_is_sensitive_host_fd_path(orig_copy, caller)) {
            out_buf[0] = '\0';
            *out_len = 1U;
            return YES;
        }
        char vout[PATH_MAX];
        const char *virt = pt_virtualize_path_for_app(orig_copy, vout, sizeof(vout), YES);
        if (virt != NULL && virt != orig_copy) {
            size_t l = strlcpy(out_buf, virt, PATH_MAX);
            *out_len = (l < PATH_MAX) ? (l + 1U) : PATH_MAX;
            return YES;
        }
        return NO;
    }
    if (group == PT_ATTR_GROUP_FORK && bit == ATTR_CMNEXT_NOFIRMLINKPATH) {
        if (pt_is_sensitive_host_fd_path(orig_copy, caller)) {
            out_buf[0] = '\0';
            *out_len = 1U;
            return YES;
        }
        char vout[PATH_MAX];
        const char *virt = pt_virtualize_path_for_app(orig_copy, vout, sizeof(vout), YES);
        if (virt != NULL && virt != orig_copy) {
            size_t l = strlcpy(out_buf, virt, PATH_MAX);
            *out_len = (l < PATH_MAX) ? (l + 1U) : PATH_MAX;
            return YES;
        }
        return NO;
    }
    return NO;
}

typedef struct {
    pt_attr_group_t group;
    uint32_t bit;
    size_t ref_off;
    BOOL is_string_sanitized;
    const void *payload;
    size_t payload_len;
    char storage[PATH_MAX];
} pt_attr_repack_slot_t;

static BOOL pt_repack_attr_record(const struct attrlist *alist,
                                  const char *src_rec,
                                  size_t src_rec_len,
                                  uint64_t options,
                                  int fd_for_dp,
                                  const char *path_for_dp,
                                  BOOL is_synth_sysver,
                                  const char *ancestor_path,
                                  const void *caller,
                                  char *dst_buf,
                                  size_t dst_cap,
                                  size_t *out_needed_len) {
    if (out_needed_len != NULL) {
        *out_needed_len = 0U;
    }
    if (alist == NULL || src_rec == NULL || src_rec_len < sizeof(uint32_t)) {
        return NO;
    }
    uint32_t raw_len = *(const uint32_t *)src_rec;
    if (raw_len < sizeof(uint32_t) || (size_t)raw_len > src_rec_len) {
        return NO;
    }
    static const struct {
        pt_attr_group_t group;
        uint32_t bit;
        BOOL is_san;
    } kRefSpecs[] = {
        { PT_ATTR_GROUP_COMMON, ATTR_CMN_NAME, YES },
        { PT_ATTR_GROUP_COMMON, ATTR_CMN_EXTENDED_SECURITY, NO },
        { PT_ATTR_GROUP_COMMON, ATTR_CMN_FULLPATH, YES },
        { PT_ATTR_GROUP_VOL, ATTR_VOL_MOUNTPOINT, YES },
        { PT_ATTR_GROUP_VOL, ATTR_VOL_NAME, YES },
        { PT_ATTR_GROUP_VOL, ATTR_VOL_MOUNTEDDEVICE, YES },
        { PT_ATTR_GROUP_VOL, ATTR_VOL_FSTYPENAME, NO },
        { PT_ATTR_GROUP_FILE, ATTR_FILE_FORKLIST, NO },
        { PT_ATTR_GROUP_FORK, ATTR_CMNEXT_RELPATH, YES },
        { PT_ATTR_GROUP_FORK, ATTR_CMNEXT_NOFIRMLINKPATH, YES },
    };
    pt_attr_repack_slot_t slots[sizeof(kRefSpecs) / sizeof(kRefSpecs[0])];
    size_t nslots = 0U;
    int obj_is_dir = -1;
    if ((alist->commonattr & ATTR_CMN_RETURNED_ATTRS) == 0 &&
        (alist->dirattr != 0U || alist->fileattr != 0U)) {
        BOOL has_ot = NO;
        size_t ot_off = pt_attr_offset_in_record_ex(alist, src_rec, raw_len, options, -1, PT_ATTR_GROUP_COMMON, ATTR_CMN_OBJTYPE, &has_ot);
        if (has_ot && ot_off + sizeof(fsobj_type_t) <= raw_len) {
            fsobj_type_t ot = 0;
            memcpy(&ot, src_rec + ot_off, sizeof(ot));
            if (ot == VDIR) {
                obj_is_dir = 1;
            } else if (ot != 0) {
                obj_is_dir = 0;
            }
        } else if (fd_for_dp >= 0) {
            struct stat st;
            if (fstat(fd_for_dp, &st) == 0) {
                obj_is_dir = S_ISDIR(st.st_mode) ? 1 : 0;
            }
        } else if (path_for_dp != NULL && path_for_dp[0] != '\0') {
            struct stat st;
            if (((options & FSOPT_NOFOLLOW) ? lstat(path_for_dp, &st) : stat(path_for_dp, &st)) == 0) {
                obj_is_dir = S_ISDIR(st.st_mode) ? 1 : 0;
            }
        }
        if (obj_is_dir < 0 && alist->dirattr != 0U && alist->fileattr != 0U) {
            return NO;
        }
    }
    char anc_rel_buf[PATH_MAX];
    size_t fixed_end = sizeof(uint32_t);
    if ((alist->commonattr & ATTR_CMN_RETURNED_ATTRS) != 0) {
        fixed_end += sizeof(attribute_set_t);
    }
    for (size_t i = 0; i < sizeof(kRefSpecs) / sizeof(kRefSpecs[0]); i++) {
        BOOL present = NO;
        size_t off = pt_attr_offset_in_record_ex(alist, src_rec, raw_len, options, obj_is_dir, kRefSpecs[i].group, kRefSpecs[i].bit, &present);
        if (!present || off + sizeof(attrreference_t) > raw_len) {
            continue;
        }
        if (off + sizeof(attrreference_t) > fixed_end) {
            fixed_end = off + sizeof(attrreference_t);
        }
        pt_attr_repack_slot_t *sl = &slots[nslots++];
        sl->group = kRefSpecs[i].group;
        sl->bit = kRefSpecs[i].bit;
        sl->ref_off = off;
        sl->is_string_sanitized = kRefSpecs[i].is_san;
        sl->payload = NULL;
        sl->payload_len = 0U;
        const attrreference_t *sref = (const attrreference_t *)(src_rec + off);
        const char *ov = sl->is_string_sanitized
            ? pt_attr_override_for_field(sl->group, sl->bit, is_synth_sysver, ancestor_path, anc_rel_buf, NULL)
            : NULL;
        size_t rlen = 0U;
        BOOL allow_user_cmn_name = (path_for_dp != NULL &&
                                    pt_path_is_container_documents_or_tmp(path_for_dp) &&
                                    !pt_is_hidden_path(path_for_dp, caller));
        if (sl->is_string_sanitized &&
            pt_compute_attr_ref_replacement(alist, src_rec, raw_len, options, sl->group, sl->bit,
                                            sref, ov, allow_user_cmn_name, caller, sl->storage, &rlen)) {
            sl->payload = sl->storage;
            sl->payload_len = rlen;
        } else if (sref->attr_dataoffset > 0 && sref->attr_length > 0U) {
            uintptr_t pstart = (uintptr_t)sref + (uintptr_t)sref->attr_dataoffset;
            uintptr_t rend = (uintptr_t)src_rec + (uintptr_t)raw_len;
            if (pstart >= (uintptr_t)src_rec && pstart < rend) {
                size_t avail = (size_t)(rend - pstart);
                sl->payload = (const void *)pstart;
                sl->payload_len = (sref->attr_length <= avail) ? (size_t)sref->attr_length : avail;
            }
        }
    }
    // Check if any fixed non-ref field sits past the last attrreference_t by scanning layout boundary cleanly.
    for (pt_attr_group_t g = PT_ATTR_GROUP_COMMON; g <= PT_ATTR_GROUP_FORK; g++) {
        // Determine exact end of fixed fields by locating an unused high bit in each group, else use raw min attr_dataoffset.
        if (g == PT_ATTR_GROUP_FORK && (options & FSOPT_ATTR_CMN_EXTENDED) == 0) continue;
        static const uint32_t kLastBits[] = {
            ATTR_CMN_DATA_PROTECT_FLAGS,
            ATTR_VOL_OWNER,
            ATTR_DIR_DATALENGTH,
            ATTR_FILE_RSRCEXTENTS,
            ATTR_CMNEXT_NOFIRMLINKPATH,
        };
        static const size_t kLastSizes[] = {
            sizeof(uint32_t),
            sizeof(uid_t),
            sizeof(off_t),
            sizeof(extentrecord),
            sizeof(attrreference_t),
        };
        BOOL p = NO;
        size_t o = pt_attr_offset_in_record_ex(alist, src_rec, raw_len, options, obj_is_dir, g, kLastBits[g], &p);
        if (p && o + kLastSizes[g] > fixed_end) {
            fixed_end = o + kLastSizes[g];
        }
    }
    fixed_end = (fixed_end + 3U) & ~3U;
    if (nslots == 0U) {
        if (out_needed_len != NULL) {
            *out_needed_len = raw_len;
        }
        if (dst_buf == NULL || raw_len > dst_cap) {
            return NO;
        }
        memcpy(dst_buf, src_rec, raw_len);
        *(uint32_t *)dst_buf = raw_len;
        pt_sanitize_attr_scalars_in_record(alist, dst_buf, dst_cap, options, fd_for_dp, path_for_dp, is_synth_sysver, ancestor_path);
        return YES;
    }
    // Preserve any unmodeled trailing fixed fields between fixed_end and the smallest valid attrreference target.
    size_t min_var_off = raw_len;
    for (size_t i = 0; i < nslots; i++) {
        const attrreference_t *sref = (const attrreference_t *)(src_rec + slots[i].ref_off);
        if (sref->attr_dataoffset > 0 && sref->attr_length > 0U) {
            size_t abs_target = slots[i].ref_off + (size_t)sref->attr_dataoffset;
            if (abs_target >= fixed_end && abs_target < min_var_off) {
                min_var_off = abs_target;
            }
        }
    }
    fixed_end = (min_var_off < raw_len) ? min_var_off : raw_len;
    fixed_end = (fixed_end + 3U) & ~3U;
    if (fixed_end > raw_len) {
        return NO;
    }
    size_t needed_len = fixed_end;
    for (size_t i = 0; i < nslots; i++) {
        if (slots[i].payload_len > 0U) {
            needed_len += ((slots[i].payload_len + 3U) & ~3U);
        }
    }
    if (out_needed_len != NULL) {
        *out_needed_len = needed_len;
    }
    if (dst_buf == NULL || needed_len > dst_cap) {
        return NO;
    }
    memcpy(dst_buf, src_rec, fixed_end);
    size_t cursor = fixed_end;
    for (size_t i = 0; i < nslots; i++) {
        attrreference_t *dref = (attrreference_t *)(dst_buf + slots[i].ref_off);
        if (slots[i].payload != NULL && slots[i].payload_len > 0U) {
            size_t aligned = (slots[i].payload_len + 3U) & ~3U;
            memset(dst_buf + cursor, 0, aligned);
            memcpy(dst_buf + cursor, slots[i].payload, slots[i].payload_len);
            dref->attr_dataoffset = (int32_t)(cursor - slots[i].ref_off);
            dref->attr_length = (uint32_t)slots[i].payload_len;
            cursor += aligned;
        } else {
            dref->attr_dataoffset = 0;
            dref->attr_length = 0U;
        }
    }
    *(uint32_t *)dst_buf = (uint32_t)needed_len;
    pt_sanitize_attr_scalars_in_record(alist, dst_buf, dst_cap, options, fd_for_dp, path_for_dp, is_synth_sysver, ancestor_path);
    return YES;
}

static void pt_sanitize_attr_record_common(const struct attrlist *alist,
                                           char *rec_ptr,
                                           size_t max_rec_cap,
                                           uint64_t options,
                                           BOOL can_grow_record,
                                           int fd_for_dp,
                                           const char *path_for_dp,
                                           BOOL is_synth_sysver,
                                           const char *ancestor_path,
                                           const void *caller) {
    if (alist == NULL || rec_ptr == NULL || max_rec_cap < sizeof(uint32_t)) {
        return;
    }
    pt_sanitize_attr_scalars_in_record(alist, rec_ptr, max_rec_cap, options, fd_for_dp, path_for_dp, is_synth_sysver, ancestor_path);
    const char *name_ov = is_synth_sysver ? "SystemVersion.plist" : NULL;
    const char *full_ov = is_synth_sysver ? "/System/Library/CoreServices/SystemVersion.plist" : NULL;
    const char *mp_ov = is_synth_sysver ? "/" : NULL;
    const char *vname_ov = is_synth_sysver ? "System" : NULL;
    const char *vdev_ov = is_synth_sysver ? "/dev/disk0s1s1" : NULL;
    const char *rel_ov = is_synth_sysver ? "System/Library/CoreServices/SystemVersion.plist" : NULL;
    const char *nflink_ov = is_synth_sysver ? "/System/Library/CoreServices/SystemVersion.plist" : NULL;
    if (ancestor_path != NULL) {
        const char *base = strrchr(ancestor_path, '/');
        name_ov = (base != NULL && base[1] != '\0') ? (base + 1) : "/";
        full_ov = ancestor_path;
        mp_ov = "/private/var";
        vname_ov = "Data";
        vdev_ov = "/dev/disk0s1s2";
        rel_ov = (ancestor_path[0] == '/') ? (ancestor_path + 1) : ancestor_path;
        nflink_ov = ancestor_path;
    }
    struct {
        uint32_t mask;
        uint32_t bit;
        pt_attr_group_t grp;
        BOOL is_mp;
        const char *ov;
    } specs[] = {
        { alist->commonattr, ATTR_CMN_NAME,          PT_ATTR_GROUP_COMMON, NO,  name_ov },
        { alist->commonattr, ATTR_CMN_FULLPATH,      PT_ATTR_GROUP_COMMON, NO,  full_ov },
        { alist->volattr,    ATTR_VOL_MOUNTPOINT,    PT_ATTR_GROUP_VOL,    YES, mp_ov },
        { alist->volattr,    ATTR_VOL_NAME,          PT_ATTR_GROUP_VOL,    NO,  vname_ov },
        { alist->volattr,    ATTR_VOL_MOUNTEDDEVICE, PT_ATTR_GROUP_VOL,    NO,  vdev_ov },
    };
    BOOL allow_user_cmn_name = (path_for_dp != NULL &&
                                pt_path_is_container_documents_or_tmp(path_for_dp) &&
                                !pt_is_hidden_path(path_for_dp, caller));
    for (size_t i = 0; i < sizeof(specs) / sizeof(specs[0]); i++) {
        if ((specs[i].mask & specs[i].bit) != 0) {
            pt_sanitize_attr_path_ref(alist, rec_ptr, max_rec_cap, options, can_grow_record,
                                      specs[i].grp, specs[i].bit, specs[i].is_mp, specs[i].ov,
                                      allow_user_cmn_name, caller);
        }
    }
    if ((options & FSOPT_ATTR_CMN_EXTENDED) != 0) {
        if ((alist->forkattr & ATTR_CMNEXT_RELPATH) != 0) {
            pt_sanitize_attr_path_ref(alist, rec_ptr, max_rec_cap, options, can_grow_record,
                                      PT_ATTR_GROUP_FORK, ATTR_CMNEXT_RELPATH, NO, rel_ov,
                                      allow_user_cmn_name, caller);
        }
        if ((alist->forkattr & ATTR_CMNEXT_NOFIRMLINKPATH) != 0) {
            pt_sanitize_attr_path_ref(alist, rec_ptr, max_rec_cap, options, can_grow_record,
                                      PT_ATTR_GROUP_FORK, ATTR_CMNEXT_NOFIRMLINKPATH, NO, nflink_ov,
                                      allow_user_cmn_name, caller);
        }
    }
}

static void pt_finalize_single_attr_record(const struct attrlist *alist,
                                           void *attrBuf,
                                           size_t attrBufSize,
                                           uint64_t options,
                                           BOOL is_at,
                                           int fd,
                                           const char *resolved,
                                           const char *query_path,
                                           int fd_for_dp,
                                           const char *dp_path,
                                           BOOL is_sysver,
                                           const char *ancestor_override,
                                           const void *caller) {
    if (alist == NULL || attrBuf == NULL || attrBufSize < sizeof(uint32_t)) {
        return;
    }
    uint32_t orig_full = *(uint32_t *)attrBuf;
    const char *raw_src = (const char *)attrBuf;
    size_t raw_src_cap = attrBufSize;
    char *heap_raw = NULL;
    char stack_raw[4096];

    if (orig_full >= sizeof(uint32_t) &&
        (size_t)orig_full > attrBufSize &&
        (options & FSOPT_REPORT_FULLSIZE) != 0 &&
        orig_full <= 65536U) {
        char *scratch = (orig_full <= sizeof(stack_raw)) ? stack_raw : (char *)malloc(orig_full);
        if (scratch != NULL) {
            if (scratch != stack_raw) {
                heap_raw = scratch;
            }
            int saved_errno = errno;
            int rq = -1;
            if (fd_for_dp >= 0) {
                rq = fgetattrlist(fd_for_dp, (void *)alist, scratch, orig_full, (unsigned int)options);
            } else if (is_at && ancestor_override == NULL) {
                rq = getattrlistat(fd, resolved, (void *)alist, scratch, orig_full, (unsigned long)options);
            } else {
                rq = getattrlist(query_path, (void *)alist, scratch, orig_full, (unsigned int)options);
            }
            errno = saved_errno;
            if (rq == 0 && *(uint32_t *)scratch <= orig_full) {
                raw_src = scratch;
                raw_src_cap = orig_full;
            }
        }
    }

    size_t raw_rec_len = (raw_src_cap >= sizeof(uint32_t)) ? (size_t)(*(const uint32_t *)raw_src) : 0U;
    if (raw_rec_len >= sizeof(uint32_t) && raw_rec_len <= raw_src_cap) {
        char stack_rep[2048];
        size_t rep_cap = sizeof(stack_rep);
        char *rep_buf = stack_rep;
        char *heap_rep = NULL;
        size_t needed_len = 0U;
        BOOL repacked = pt_repack_attr_record(alist, raw_src, raw_rec_len, options, fd_for_dp, dp_path,
                                              is_sysver, ancestor_override, caller, rep_buf, rep_cap, &needed_len);
        if (!repacked && needed_len > rep_cap && needed_len <= 65536U) {
            heap_rep = (char *)malloc(needed_len);
            if (heap_rep != NULL) {
                rep_buf = heap_rep;
                rep_cap = needed_len;
                repacked = pt_repack_attr_record(alist, raw_src, raw_rec_len, options, fd_for_dp, dp_path,
                                                 is_sysver, ancestor_override, caller, rep_buf, rep_cap, &needed_len);
            }
        }
        if (repacked && needed_len >= sizeof(uint32_t)) {
            if (needed_len <= attrBufSize) {
                memcpy(attrBuf, rep_buf, needed_len);
                free(heap_rep);
                free(heap_raw);
                return;
            }
            if ((options & FSOPT_REPORT_FULLSIZE) != 0) {
                size_t copy_n = (attrBufSize < needed_len) ? attrBufSize : needed_len;
                memcpy(attrBuf, rep_buf, copy_n);
                *(uint32_t *)attrBuf = (uint32_t)needed_len;
                free(heap_rep);
                free(heap_raw);
                return;
            }
        }
        free(heap_rep);
    }
    free(heap_raw);
    pt_sanitize_attr_record_common(alist, (char *)attrBuf, attrBufSize, options,
                                   (options & FSOPT_REPORT_FULLSIZE) == 0,
                                   fd_for_dp, dp_path, is_sysver, ancestor_override, caller);
}

static int pt_fs_getattrlist_common(BOOL is_at,
                                    int fd,
                                    const char *path,
                                    void *attrList,
                                    void *attrBuf,
                                    size_t attrBufSize,
                                    unsigned long options,
                                    const void *caller) {
    if (is_at && pt_fd_is_sensitive(fd, caller)) {
        errno = EBADF;
        return -1;
    }
    char vbuf[PATH_MAX];
    const char *resolved = NULL;
    pt_fs_path_disposition_t disp = pt_prepare_fs_path_at_ro(is_at ? fd : AT_FDCWD, path, caller, vbuf, sizeof(vbuf), &resolved);
    if (disp == PT_FS_PATH_HIDDEN) {
        errno = ENOENT;
        return -1;
    }
    int ret = -1;
    const char *ancestor_override = NULL;
    const char *query_path = resolved;
    if (disp == PT_FS_PATH_VIRTUAL_ANCESTOR) {
        ancestor_override = (resolved != NULL) ? resolved : "/private/var/mobile";
        pt_ensure_data_container_map();
        query_path = (s_real_data_container_len > 0) ? s_real_data_container_dir : "/private/var";
        ret = getattrlist(query_path, attrList, attrBuf, attrBufSize, (unsigned int)options);
    } else {
        ret = is_at
            ? getattrlistat(fd, resolved, attrList, attrBuf, attrBufSize, options)
            : getattrlist(resolved, attrList, attrBuf, attrBufSize, (unsigned int)options);
    }
    if (ret == 0 && attrList != NULL && attrBuf != NULL && attrBufSize >= sizeof(uint32_t) &&
        !pt_is_effective_system_or_playtools_caller(caller)) {
        BOOL is_sysver = (ancestor_override == NULL) ? pt_is_synth_system_version_path(query_path) : NO;
        char dp_at_buf[PATH_MAX];
        const char *dp_path = NULL;
        if (ancestor_override == NULL) {
            if (!is_at) {
                dp_path = query_path;
            } else if (resolved != NULL && resolved[0] == '/') {
                dp_path = resolved;
            } else if (fd >= 0 && resolved != NULL && resolved[0] != '\0') {
                char dir_abs[PATH_MAX];
                int saved_e = errno;
                if (fcntl(fd, F_GETPATH, dir_abs) != -1 && dir_abs[0] == '/') {
                    int dn = snprintf(dp_at_buf, sizeof(dp_at_buf), "%s/%s", dir_abs, resolved);
                    if (dn > 0 && (size_t)dn < sizeof(dp_at_buf)) {
                        dp_path = dp_at_buf;
                    }
                }
                errno = saved_e;
            }
        }
        pt_finalize_single_attr_record((const struct attrlist *)attrList, attrBuf, attrBufSize, (uint64_t)options,
                                       is_at, fd, resolved, query_path, -1, dp_path, is_sysver, ancestor_override, caller);
    }
    return ret;
}

__attribute__((visibility("hidden")))
int pt_fs_getattrlist_with_caller(const char *path,
                                  void *attrList,
                                  void *attrBuf,
                                  size_t attrBufSize,
                                  unsigned int options,
                                  const void *caller) {
    return pt_fs_getattrlist_common(NO, AT_FDCWD, path, attrList, attrBuf, attrBufSize, (unsigned long)options, caller);
}

static int pt_getattrlist(const char *path, void *attrList, void *attrBuf, size_t attrBufSize, unsigned int options) {
    return pt_fs_getattrlist_with_caller(path, attrList, attrBuf, attrBufSize, options, __builtin_return_address(0));
}

__attribute__((visibility("hidden")))
int pt_fs_fgetattrlist_with_caller(int fd,
                                   void *attrList,
                                   void *attrBuf,
                                   size_t attrBufSize,
                                   unsigned int options,
                                   const void *caller) {
    BOOL is_sys = pt_is_effective_system_or_playtools_caller(caller);
    if (!is_sys && pt_fd_is_sensitive(fd, caller)) {
        errno = EBADF;
        return -1;
    }
    int ret = fgetattrlist(fd, attrList, attrBuf, attrBufSize, options);
    if (ret == 0 && attrList != NULL && attrBuf != NULL && attrBufSize >= sizeof(uint32_t) && !is_sys) {
        BOOL is_sysver = NO;
        struct stat st;
        int saved_errno = errno;
        if (fstat(fd, &st) == 0 && pt_is_synth_system_version_stat(st.st_dev, st.st_ino)) {
            is_sysver = YES;
        }
        errno = saved_errno;
        pt_finalize_single_attr_record((const struct attrlist *)attrList, attrBuf, attrBufSize, (uint64_t)options,
                                       NO, -1, NULL, NULL, fd, NULL, is_sysver, NULL, caller);
    }
    return ret;
}

static int pt_fgetattrlist(int fd, void *attrList, void *attrBuf, size_t attrBufSize, unsigned int options) {
    return pt_fs_fgetattrlist_with_caller(fd, attrList, attrBuf, attrBufSize, options, __builtin_return_address(0));
}

__attribute__((visibility("hidden")))
int pt_fs_getattrlistat_with_caller(int fd,
                                    const char *path,
                                    void *attrList,
                                    void *attrBuf,
                                    size_t attrBufSize,
                                    unsigned long options,
                                    const void *caller) {
    return pt_fs_getattrlist_common(YES, fd, path, attrList, attrBuf, attrBufSize, options, caller);
}

static int pt_getattrlistat(int fd, const char *path, void *attrList, void *attrBuf, size_t attrBufSize, unsigned long options) {
    return pt_fs_getattrlistat_with_caller(fd, path, attrList, attrBuf, attrBufSize, options, __builtin_return_address(0));
}

typedef struct {
    int dirfd;
    dev_t dir_dev;
    ino_t dir_ino;
    off_t expected_pos;
    struct attrlist alist;
    uint64_t options;
    uint8_t *buf;
    size_t len;
    size_t off;
    uint64_t seq;
} pt_attr_bulk_queue_slot_t;

#define PT_ATTR_BULK_QUEUE_SLOTS 8U
static os_unfair_lock s_attr_bulk_q_lock = OS_UNFAIR_LOCK_INIT;
static _Atomic uint32_t s_attr_bulk_q_active = 0U;
static pt_attr_bulk_queue_slot_t s_attr_bulk_q[PT_ATTR_BULK_QUEUE_SLOTS];
static uint64_t s_attr_bulk_seq = 0;

static void pt_attr_bulk_clear_slot_locked(pt_attr_bulk_queue_slot_t *s) {
    if (s->buf != NULL) {
        free(s->buf);
        uint32_t cur = atomic_load_explicit(&s_attr_bulk_q_active, memory_order_relaxed);
        if (cur > 0U) {
            atomic_store_explicit(&s_attr_bulk_q_active, cur - 1U, memory_order_release);
        }
    }
    memset(s, 0, sizeof(*s));
    s->dirfd = -1;
}

__attribute__((visibility("hidden"))) void pt_attr_invalidate_dir_fd(int fd) {
    if (fd < 0 || atomic_load_explicit(&s_attr_bulk_q_active, memory_order_acquire) == 0U) {
        return;
    }
    os_unfair_lock_lock(&s_attr_bulk_q_lock);
    for (size_t i = 0; i < PT_ATTR_BULK_QUEUE_SLOTS; i++) {
        if (s_attr_bulk_q[i].buf != NULL && s_attr_bulk_q[i].dirfd == fd) {
            pt_attr_bulk_clear_slot_locked(&s_attr_bulk_q[i]);
        }
    }
    os_unfair_lock_unlock(&s_attr_bulk_q_lock);
}

static int pt_attr_bulk_drain_queued(int dirfd,
                                     const struct attrlist *alist,
                                     void *attrBuf,
                                     size_t attrBufSize,
                                     uint64_t options,
                                     BOOL *out_had_queue) {
    *out_had_queue = NO;
    if (dirfd < 0 || atomic_load_explicit(&s_attr_bulk_q_active, memory_order_acquire) == 0U) {
        return 0;
    }
    int saved_errno = errno;
    off_t cur_pos = lseek(dirfd, 0, SEEK_CUR);
    struct stat dst;
    BOOL have_stat = (fstat(dirfd, &dst) == 0);
    errno = saved_errno;
    os_unfair_lock_lock(&s_attr_bulk_q_lock);
    int slot_idx = -1;
    for (size_t i = 0; i < PT_ATTR_BULK_QUEUE_SLOTS; i++) {
        if (s_attr_bulk_q[i].buf != NULL && s_attr_bulk_q[i].dirfd == dirfd) {
            slot_idx = (int)i;
            break;
        }
    }
    if (slot_idx < 0) {
        os_unfair_lock_unlock(&s_attr_bulk_q_lock);
        return 0;
    }
    pt_attr_bulk_queue_slot_t *s = &s_attr_bulk_q[slot_idx];
    if (cur_pos < 0 ||
        s->expected_pos < 0 ||
        cur_pos != s->expected_pos ||
        !have_stat ||
        dst.st_dev != s->dir_dev ||
        dst.st_ino != s->dir_ino ||
        s->options != options ||
        memcmp(&s->alist, alist, sizeof(*alist)) != 0 ||
        s->off >= s->len) {
        pt_attr_bulk_clear_slot_locked(s);
        os_unfair_lock_unlock(&s_attr_bulk_q_lock);
        return 0;
    }
    *out_had_queue = YES;
    char *dst_ptr = (char *)attrBuf;
    size_t rem = attrBufSize;
    int drained = 0;
    while (s->off + sizeof(uint32_t) <= s->len) {
        uint32_t rec_len = *(const uint32_t *)(s->buf + s->off);
        if (rec_len < sizeof(uint32_t) || s->off + rec_len > s->len) {
            s->off = s->len;
            break;
        }
        if ((size_t)rec_len > rem) {
            break;
        }
        memcpy(dst_ptr, s->buf + s->off, rec_len);
        dst_ptr += rec_len;
        rem -= rec_len;
        s->off += rec_len;
        drained++;
    }
    if (s->off >= s->len) {
        pt_attr_bulk_clear_slot_locked(s);
    }
    os_unfair_lock_unlock(&s_attr_bulk_q_lock);
    return drained;
}

static void pt_attr_bulk_enqueue_overflow(int dirfd,
                                          const struct attrlist *alist,
                                          uint64_t options,
                                          const uint8_t *data,
                                          size_t len) {
    if (dirfd < 0 || alist == NULL || data == NULL || len == 0U) {
        return;
    }
    int saved_errno = errno;
    off_t seek_pos = lseek(dirfd, 0, SEEK_CUR);
    struct stat dst;
    if (seek_pos < 0 || fstat(dirfd, &dst) != 0) {
        errno = saved_errno;
        return;
    }
    errno = saved_errno;
    uint8_t *copy = (uint8_t *)malloc(len);
    if (copy == NULL) {
        return;
    }
    memcpy(copy, data, len);
    os_unfair_lock_lock(&s_attr_bulk_q_lock);
    size_t target = 0U;
    uint64_t oldest_seq = UINT64_MAX;
    for (size_t i = 0; i < PT_ATTR_BULK_QUEUE_SLOTS; i++) {
        if (s_attr_bulk_q[i].buf != NULL && s_attr_bulk_q[i].dirfd == dirfd) {
            target = i;
            break;
        }
        if (s_attr_bulk_q[i].buf == NULL) {
            target = i;
            oldest_seq = 0;
        } else if (s_attr_bulk_q[i].seq < oldest_seq) {
            oldest_seq = s_attr_bulk_q[i].seq;
            target = i;
        }
    }
    pt_attr_bulk_clear_slot_locked(&s_attr_bulk_q[target]);
    s_attr_bulk_q[target].dirfd = dirfd;
    s_attr_bulk_q[target].dir_dev = dst.st_dev;
    s_attr_bulk_q[target].dir_ino = dst.st_ino;
    s_attr_bulk_q[target].expected_pos = seek_pos;
    s_attr_bulk_q[target].alist = *alist;
    s_attr_bulk_q[target].options = options;
    s_attr_bulk_q[target].buf = copy;
    s_attr_bulk_q[target].len = len;
    s_attr_bulk_q[target].off = 0U;
    s_attr_bulk_q[target].seq = ++s_attr_bulk_seq;
    uint32_t cur = atomic_load_explicit(&s_attr_bulk_q_active, memory_order_relaxed);
    atomic_store_explicit(&s_attr_bulk_q_active, cur + 1U, memory_order_release);
    os_unfair_lock_unlock(&s_attr_bulk_q_lock);
}

static uint32_t pt_strip_cmn_name_from_record(const struct attrlist *req_with_name,
                                              char *rec_ptr,
                                              uint32_t rec_len,
                                              uint64_t options) {
    BOOL has_name = NO;
    size_t name_off = pt_attr_cmn_offset_in_record(req_with_name, rec_ptr, rec_len, options, ATTR_CMN_NAME, &has_name);
    if ((req_with_name->commonattr & ATTR_CMN_RETURNED_ATTRS) != 0 &&
        sizeof(uint32_t) + sizeof(attribute_set_t) <= rec_len) {
        attribute_set_t *ret_attrs = (attribute_set_t *)(rec_ptr + sizeof(uint32_t));
        ret_attrs->commonattr &= ~(uint32_t)ATTR_CMN_NAME;
    }
    if (!has_name || name_off + sizeof(attrreference_t) > rec_len) {
        return rec_len;
    }
    size_t tail_len = (size_t)rec_len - (name_off + sizeof(attrreference_t));
    if (tail_len > 0U) {
        memmove(rec_ptr + name_off, rec_ptr + name_off + sizeof(attrreference_t), tail_len);
    }
    uint32_t new_len = rec_len - (uint32_t)sizeof(attrreference_t);
    *(uint32_t *)rec_ptr = new_len;
    return new_len;
}

__attribute__((visibility("hidden")))
int pt_fs_getattrlistbulk_with_caller(int dirfd,
                                      void *attrList,
                                      void *attrBuf,
                                      size_t attrBufSize,
                                      uint64_t options,
                                      const void *caller) {
    BOOL is_sys = pt_is_effective_system_or_playtools_caller(caller);
    if (is_sys) {
        return getattrlistbulk(dirfd, attrList, attrBuf, attrBufSize, options);
    }
    if (pt_is_hidden_fd(dirfd)) {
        errno = EBADF;
        return -1;
    }
    char dirpath[PATH_MAX];
    dirpath[0] = '\0';
    if (dirfd >= 0 && fcntl(dirfd, F_GETPATH, dirpath) != -1 && pt_is_sensitive_host_fd_path(dirpath, caller)) {
        errno = ENOENT;
        return -1;
    }
    const struct attrlist *alist = (const struct attrlist *)attrList;
    if (attrBuf == NULL || alist == NULL || attrBufSize == 0U) {
        return getattrlistbulk(dirfd, attrList, attrBuf, attrBufSize, options);
    }
    BOOL had_queue = NO;
    int drained = pt_attr_bulk_drain_queued(dirfd, alist, attrBuf, attrBufSize, options, &had_queue);
    if (had_queue) {
        if (drained > 0) {
            return drained;
        }
        errno = ERANGE;
        return -1;
    }

    BOOL added_name = ((alist->commonattr & ATTR_CMN_NAME) == 0);
    struct attrlist req_alist = *alist;
    if (added_name) {
        req_alist.commonattr |= ATTR_CMN_NAME;
    }
    const size_t kbuf_cap = (added_name && attrBufSize <= (128U * 1024U))
        ? (attrBufSize + 512U)
        : attrBufSize;

    int is_sys_int = 0;
    int in_data_root = (dirpath[0] != '\0') ? (pt_path_equals_real_data_root(dirpath) ? 1 : 0) : -1;
    for (;;) {
        char stack_kbuf[2560];
        char *heap_kbuf = NULL;
        char *kbuf = stack_kbuf;
        if (kbuf_cap > sizeof(stack_kbuf)) {
            heap_kbuf = (char *)malloc(kbuf_cap);
            if (heap_kbuf == NULL) {
                errno = ENOMEM;
                return -1;
            }
            kbuf = heap_kbuf;
        }
        int count = getattrlistbulk(dirfd, added_name ? &req_alist : attrList, kbuf, kbuf_cap, options);
        if (count <= 0) {
            free(heap_kbuf);
            return count;
        }
        char *read_ptr = kbuf;
        char *kbuf_end = kbuf + kbuf_cap;
        char *write_ptr = (char *)attrBuf;
        char *dst_end = (char *)attrBuf + attrBufSize;
        uint8_t *overflow_buf = NULL;
        size_t overflow_len = 0U;
        size_t overflow_cap = 0U;
        int kept = 0;
        int queued_cnt = 0;
        BOOL spilling = NO;

        for (int i = 0; i < count && read_ptr + sizeof(uint32_t) <= kbuf_end; i++) {
            uint32_t rec_len = *(const uint32_t *)read_ptr;
            if (rec_len < sizeof(uint32_t) || read_ptr + rec_len > kbuf_end) {
                break;
            }
            BOOL hide = NO;
            char nbuf[NAME_MAX + 1];
            nbuf[0] = '\0';
            BOOL has_name = NO;
            const struct attrlist *lookup_alist = added_name ? &req_alist : alist;
            size_t name_off = pt_attr_cmn_offset_in_record(lookup_alist, read_ptr, rec_len, options, ATTR_CMN_NAME, &has_name);
            if (has_name && name_off + sizeof(attrreference_t) <= rec_len) {
                const attrreference_t *nref = (const attrreference_t *)(read_ptr + name_off);
                uintptr_t nstart = (uintptr_t)nref + (uintptr_t)nref->attr_dataoffset;
                uintptr_t nend = (uintptr_t)read_ptr + (uintptr_t)rec_len;
                if (nref->attr_dataoffset > 0 && nstart >= (uintptr_t)read_ptr && nstart < nend) {
                    size_t nmax = (size_t)(nend - nstart);
                    size_t nc = (nref->attr_length < nmax) ? (size_t)nref->attr_length : nmax;
                    if (nc >= sizeof(nbuf)) nc = sizeof(nbuf) - 1U;
                    memcpy(nbuf, (const void *)nstart, nc);
                    nbuf[nc] = '\0';
                    if (pt_should_hide_dirent(nbuf, DT_UNKNOWN, caller, &is_sys_int, &in_data_root, NULL, dirfd, (dirpath[0] != '\0') ? dirpath : NULL)) {
                        hide = YES;
                    }
                }
            }
            if (!hide) {
                if (added_name) {
                    rec_len = pt_strip_cmn_name_from_record(&req_alist, read_ptr, rec_len, options);
                }
                char item_path_buf[PATH_MAX];
                const char *item_path = NULL;
                if (((alist->commonattr & ATTR_CMN_DATA_PROTECT_FLAGS) != 0 ||
                     (dirpath[0] != '\0' && pt_path_is_container_documents_or_tmp(dirpath))) &&
                    dirpath[0] != '\0' && nbuf[0] != '\0') {
                    int ipn = snprintf(item_path_buf, sizeof(item_path_buf), "%s/%s", dirpath, nbuf);
                    if (ipn > 0 && (size_t)ipn < sizeof(item_path_buf)) {
                        item_path = item_path_buf;
                    }
                }
                char stack_rec[2048];
                char *heap_rec = NULL;
                char *rec_tmp = stack_rec;
                size_t rec_cap = sizeof(stack_rec);
                size_t new_len = 0U;
                BOOL ok = pt_repack_attr_record(alist, read_ptr, rec_len, options, -1, item_path, NO, NULL, caller, rec_tmp, rec_cap, &new_len);
                if (!ok && new_len > rec_cap && new_len <= 65536U) {
                    heap_rec = (char *)malloc(new_len);
                    if (heap_rec != NULL) {
                        rec_tmp = heap_rec;
                        rec_cap = new_len;
                        ok = pt_repack_attr_record(alist, read_ptr, rec_len, options, -1, item_path, NO, NULL, caller, rec_tmp, rec_cap, &new_len);
                    }
                }
                const char *emit_ptr = ok ? rec_tmp : read_ptr;
                size_t emit_len = ok ? new_len : (size_t)rec_len;
                if (!ok) {
                    pt_sanitize_attr_record_common(alist, read_ptr, rec_len, options, NO, -1, item_path, NO, NULL, caller);
                }
                if (!spilling && emit_len <= (size_t)(dst_end - write_ptr)) {
                    memcpy(write_ptr, emit_ptr, emit_len);
                    write_ptr += emit_len;
                    kept++;
                } else {
                    spilling = YES;
                    if (overflow_len + emit_len > overflow_cap) {
                        size_t new_cap = (overflow_cap == 0U) ? 4096U : overflow_cap * 2U;
                        while (new_cap < overflow_len + emit_len) new_cap *= 2U;
                        uint8_t *nb = (uint8_t *)realloc(overflow_buf, new_cap);
                        if (nb != NULL) {
                            overflow_buf = nb;
                            overflow_cap = new_cap;
                        }
                    }
                    if (overflow_buf != NULL && overflow_len + emit_len <= overflow_cap) {
                        memcpy(overflow_buf + overflow_len, emit_ptr, emit_len);
                        overflow_len += emit_len;
                        queued_cnt++;
                    }
                }
                free(heap_rec);
            }
            read_ptr += rec_len;
        }
        free(heap_kbuf);
        if (overflow_buf != NULL) {
            if (overflow_len > 0U) {
                pt_attr_bulk_enqueue_overflow(dirfd, alist, options, overflow_buf, overflow_len);
            }
            free(overflow_buf);
        }
        if (kept > 0) {
            return kept;
        }
        if (queued_cnt > 0) {
            errno = ERANGE;
            return -1;
        }
    }
}

static int pt_getattrlistbulk(int dirfd, void *attrList, void *attrBuf, size_t attrBufSize, uint64_t options) {
    return pt_fs_getattrlistbulk_with_caller(dirfd, attrList, attrBuf, attrBufSize, options, __builtin_return_address(0));
}

static void pt_maybe_record_setattr_dpclass(const struct attrlist *alist,
                                              const void *attrBuf,
                                              size_t attrBufSize,
                                              int fd,
                                              int dirfd,
                                              const char *path,
                                              unsigned int options,
                                              const void *caller) {
    if (alist == NULL || attrBuf == NULL ||
        (alist->commonattr & ATTR_CMN_DATA_PROTECT_FLAGS) == 0 ||
        !pt_is_bypass_enabled() ||
        pt_is_effective_system_or_playtools_caller(caller)) {
        return;
    }
    static const pt_attr_bit_size_t kSetCmnLayout[] = {
        { ATTR_CMN_SCRIPT,             sizeof(text_encoding_t) },
        { ATTR_CMN_CRTIME,             sizeof(struct timespec) },
        { ATTR_CMN_MODTIME,            sizeof(struct timespec) },
        { ATTR_CMN_CHGTIME,            sizeof(struct timespec) },
        { ATTR_CMN_ACCTIME,            sizeof(struct timespec) },
        { ATTR_CMN_BKUPTIME,           sizeof(struct timespec) },
        { ATTR_CMN_FNDRINFO,           32 },
        { ATTR_CMN_OWNERID,            sizeof(uid_t) },
        { ATTR_CMN_GRPID,              sizeof(gid_t) },
        { ATTR_CMN_ACCESSMASK,         sizeof(uint32_t) },
        { ATTR_CMN_FLAGS,              sizeof(uint32_t) },
        { ATTR_CMN_GEN_COUNT,          sizeof(uint32_t) },
        { ATTR_CMN_DOCUMENT_ID,        sizeof(uint32_t) },
        { ATTR_CMN_EXTENDED_SECURITY,  sizeof(attrreference_t) },
        { ATTR_CMN_UUID,               sizeof(guid_t) },
        { ATTR_CMN_GRPUUID,            sizeof(guid_t) },
        { ATTR_CMN_ADDEDTIME,          sizeof(struct timespec) },
    };
    uint32_t cmn = alist->commonattr & ~(uint32_t)ATTR_CMN_RETURNED_ATTRS;
    size_t off = 0;
    for (size_t i = 0; i < sizeof(kSetCmnLayout) / sizeof(kSetCmnLayout[0]); i++) {
        if ((cmn & kSetCmnLayout[i].bit) != 0U) {
            off += kSetCmnLayout[i].sz;
        }
    }
    if (off + sizeof(uint32_t) > attrBufSize) {
        return;
    }
    uint32_t dp = 0;
    memcpy(&dp, (const uint8_t *)attrBuf + off, sizeof(dp));
    if (dp < 1U || dp > 7U) {
        return;
    }
    if (fd >= 0) {
        struct stat fst;
        if (fstat(fd, &fst) == 0) {
            pt_record_stat_dpclass(fst.st_dev, fst.st_ino, (int)dp);
        }
    } else if (path != NULL && path[0] != '\0') {
        struct stat st;
        int atf = ((options & FSOPT_NOFOLLOW) != 0U) ? AT_SYMLINK_NOFOLLOW : 0;
        int sr = (dirfd == AT_FDCWD)
            ? ((atf != 0) ? lstat(path, &st) : stat(path, &st))
            : fstatat(dirfd, path, &st, atf);
        if (sr == 0) {
            pt_record_stat_dpclass(st.st_dev, st.st_ino, (int)dp);
        }
    }
}

static int pt_setattrlist(const char *path, void *attrList, void *attrBuf, size_t attrBufSize, unsigned int options) {
    const void *caller = __builtin_return_address(0);
    char vbuf[PATH_MAX];
    if (!pt_prepare_fs_path_for_modify(AT_FDCWD, path, caller, vbuf, sizeof(vbuf), &path, EACCES)) {
        return -1;
    }
    int ret = setattrlist(path, attrList, attrBuf, attrBufSize, options);
    if (ret == 0) {
        pt_maybe_record_setattr_dpclass((const struct attrlist *)attrList, attrBuf, attrBufSize, -1, AT_FDCWD, path, options, caller);
    }
    return ret;
}

static int pt_fsetattrlist(int fd, void *attrList, void *attrBuf, size_t attrBufSize, unsigned int options) {
    const void *caller = __builtin_return_address(0);
    if (pt_is_hidden_fd(fd) && !pt_is_effective_system_or_playtools_caller(caller)) {
        errno = EBADF;
        return -1;
    }
    if (pt_fd_is_sensitive(fd, caller)) {
        errno = EACCES;
        return -1;
    }
    int ret = fsetattrlist(fd, attrList, attrBuf, attrBufSize, options);
    if (ret == 0) {
        pt_maybe_record_setattr_dpclass((const struct attrlist *)attrList, attrBuf, attrBufSize, fd, AT_FDCWD, NULL, options, caller);
    }
    return ret;
}

static int pt_setattrlistat(int dirfd,
                            const char *path,
                            void *attrList,
                            void *attrBuf,
                            size_t attrBufSize,
                            uint32_t options) {
    const void *caller = __builtin_return_address(0);
    if (pt_is_hidden_fd(dirfd) && !pt_is_effective_system_or_playtools_caller(caller)) {
        errno = EBADF;
        return -1;
    }
    if (pt_fd_is_sensitive(dirfd, caller)) {
        errno = EACCES;
        return -1;
    }
    char vbuf[PATH_MAX];
    if (!pt_prepare_fs_path_for_modify(dirfd, path, caller, vbuf, sizeof(vbuf), &path, EACCES)) {
        return -1;
    }
    int ret = setattrlistat(dirfd, path, attrList, attrBuf, attrBufSize, options);
    if (ret == 0) {
        pt_maybe_record_setattr_dpclass((const struct attrlist *)attrList, attrBuf, attrBufSize, -1, dirfd, path, options, caller);
    }
    return ret;
}

extern int pt_orig_getdirentriesattr(int, void *, void *, size_t, void *, void *, void *, unsigned long)
    __asm__("_getdirentriesattr") __attribute__((weak_import));

static int pt_getdirentriesattr(int fd,
                                 void *attrlist,
                                 void *attrbuf,
                                 size_t attrbufsize,
                                 void *count,
                                 void *basep,
                                 void *newstate,
                                 unsigned long options) {
    const void *caller = __builtin_return_address(0);
    if (pt_is_bypass_enabled() && !pt_is_effective_system_or_playtools_caller(caller)) {
        errno = ENOTSUP;
        return -1;
    }
    if (&pt_orig_getdirentriesattr != NULL) {
        return pt_orig_getdirentriesattr(fd, attrlist, attrbuf, attrbufsize, count, basep, newstate, options);
    }
    errno = ENOSYS;
    return -1;
}

__attribute__((visibility("hidden")))
long pt_fs_pathconf_with_caller(const char *path, int name, const void *caller) {
    char vbuf[PATH_MAX];
    const char *resolved = NULL;
    pt_fs_path_disposition_t disp = pt_prepare_fs_path_ro(path, caller, vbuf, sizeof(vbuf), &resolved);
    if (disp == PT_FS_PATH_HIDDEN) {
        errno = ENOENT;
        return -1;
    }
    if (disp == PT_FS_PATH_VIRTUAL_ANCESTOR) {
        pt_ensure_data_container_map();
        resolved = (s_real_data_container_len > 0) ? s_real_data_container_dir : "/private/var";
    }
    long ret = pathconf(resolved, name);
#ifdef _PC_CASE_SENSITIVE
    if (ret >= 0 && name == _PC_CASE_SENSITIVE &&
        pt_is_bypass_enabled() &&
        !pt_is_effective_system_or_playtools_caller(caller)) {
        return 1L;
    }
#endif
    return ret;
}

static long pt_pathconf(const char *path, int name) {
    return pt_fs_pathconf_with_caller(path, name, __builtin_return_address(0));
}

__attribute__((visibility("hidden")))
long pt_fs_fpathconf_with_caller(int fd, int name, const void *caller) {
    if (fd < 0) {
        errno = EBADF;
        return -1;
    }
    BOOL is_sys = pt_is_effective_system_or_playtools_caller(caller);
    if (!is_sys && pt_fd_is_sensitive(fd, caller)) {
        errno = EBADF;
        return -1;
    }
    long ret = fpathconf(fd, name);
#ifdef _PC_CASE_SENSITIVE
    if (ret >= 0 && name == _PC_CASE_SENSITIVE && !is_sys && pt_is_bypass_enabled()) {
        return 1L;
    }
#endif
    return ret;
}

static long pt_fpathconf(int fd, int name) {
    return pt_fs_fpathconf_with_caller(fd, name, __builtin_return_address(0));
}

__attribute__((visibility("hidden"))) void pt_sanitize_statfs_entry(struct statfs *buf, const void *caller, int *inout_is_sys) {
    if (buf == NULL) {
        return;
    }
    if (*inout_is_sys < 0) {
        *inout_is_sys = pt_is_effective_system_or_playtools_caller(caller) ? 1 : 0;
    }
    if (*inout_is_sys != 0) {
        return;
    }
    BOOL sanitized = NO;
    if (strcmp(buf->f_mntonname, "/System/Volumes/Data") == 0 ||
        strncmp(buf->f_mntonname, "/Volumes/", 9) == 0 ||
        strncmp(buf->f_mntonname, "/Users/", 7) == 0 ||
        strncmp(buf->f_mntonname, "/System/Volumes/Data/Users/", 27) == 0) {
        strlcpy(buf->f_mntonname, "/private/var", sizeof(buf->f_mntonname));
        strlcpy(buf->f_mntfromname, "/dev/disk0s1s2", sizeof(buf->f_mntfromname));
        sanitized = YES;
    } else if (strcmp(buf->f_mntonname, "/System/Volumes/Preboot") == 0 ||
               strncmp(buf->f_mntonname, "/System/Volumes/Preboot/", 24) == 0) {
        strlcpy(buf->f_mntonname, "/", sizeof(buf->f_mntonname));
        strlcpy(buf->f_mntfromname, "/dev/disk0s1s1", sizeof(buf->f_mntfromname));
        sanitized = YES;
    } else if (strncmp(buf->f_mntonname, "/System/Volumes/Data/", 21) == 0) {
        char stripped[MFSTYPENAMELEN + MAXPATHLEN];
        strlcpy(stripped, buf->f_mntonname + 20, sizeof(stripped));
        strlcpy(buf->f_mntonname, stripped, sizeof(buf->f_mntonname));
        sanitized = YES;
    }
    uid_t mapped_owner = pt_map_spoofed_uid(buf->f_owner);
    if (mapped_owner != buf->f_owner) {
        buf->f_owner = mapped_owner;
        sanitized = YES;
    }
    if (strcmp(buf->f_mntonname, "/") == 0) {
        strlcpy(buf->f_mntfromname, "/dev/disk0s1s1", sizeof(buf->f_mntfromname));
        sanitized = YES;
    } else if (strcmp(buf->f_mntonname, "/private/var") == 0) {
        strlcpy(buf->f_mntfromname, "/dev/disk0s1s2", sizeof(buf->f_mntfromname));
        sanitized = YES;
    }
#ifdef MNT_DONTBROWSE
    if ((buf->f_flags & (uint32_t)MNT_DONTBROWSE) != 0U) {
        buf->f_flags &= ~(uint32_t)MNT_DONTBROWSE;
        sanitized = YES;
    }
#endif
    if (sanitized) {
        pt_shield_hit(PT_SHIELD_STATFS_GID_SANITIZED);
    }
}

static BOOL pt_should_hide_mount_entry(const struct statfs *buf) {
    if (buf == NULL) {
        return NO;
    }
    return (strcmp(buf->f_mntonname, "/") != 0 &&
            strcmp(buf->f_mntonname, "/System/Volumes/Data") != 0 &&
            strcmp(buf->f_mntonname, "/private/var") != 0 &&
            strcmp(buf->f_mntonname, "/private/var/mobile") != 0);
}

__attribute__((visibility("hidden"))) int pt_filter_statfs_array(struct statfs *buf, int count, const void *caller) {
    if (count <= 0 || buf == NULL || !pt_is_bypass_enabled()) {
        return count;
    }
    int is_sys = pt_is_effective_system_or_playtools_caller(caller) ? 1 : 0;
    if (is_sys != 0) {
        return count;
    }
    int kept = 0;
    for (int i = 0; i < count; i++) {
        if (pt_should_hide_mount_entry(&buf[i])) {
            continue;
        }
        pt_sanitize_statfs_entry(&buf[i], caller, &is_sys);
        if (kept != i) {
            buf[kept] = buf[i];
        }
        kept++;
    }
    return kept;
}

__attribute__((visibility("hidden")))
int pt_fs_statfs_with_caller_ex(const char *path,
                                struct statfs *buf,
                                int (*ext_statfs_fn)(const char *, struct statfs *, int),
                                int ext_flags,
                                const void *caller) {
    int is_sys_caller = -1;
    char vbuf[PATH_MAX];
    pt_fs_path_disposition_t disp = pt_prepare_fs_path_cached_caller_ro(path, caller, vbuf, sizeof(vbuf), &path, &is_sys_caller);
    if (disp == PT_FS_PATH_HIDDEN) {
        errno = ENOENT;
        return -1;
    }
    const char *query_path = path;
    BOOL is_synth_sysver = NO;
    if (disp == PT_FS_PATH_VIRTUAL_ANCESTOR) {
        pt_ensure_data_container_map();
        query_path = (s_real_data_container_len > 0) ? s_real_data_container_dir : "/private/var";
    } else if (pt_is_synth_system_version_path(path)) {
        if (is_sys_caller < 0) {
            is_sys_caller = pt_is_effective_system_or_playtools_caller(caller) ? 1 : 0;
        }
        if (is_sys_caller == 0 && pt_is_bypass_enabled()) {
            query_path = "/";
            is_synth_sysver = YES;
        }
    }
    int ret = (ext_statfs_fn != NULL) ? ext_statfs_fn(query_path, buf, ext_flags) : statfs(query_path, buf);
    if (ret == 0 && buf != NULL) {
        pt_sanitize_statfs_entry(buf, caller, &is_sys_caller);
        if (is_synth_sysver && is_sys_caller == 0) {
            buf->f_flags |= (uint32_t)(MNT_RDONLY | MNT_ROOTFS);
        }
    }
    return ret;
}

__attribute__((visibility("hidden")))
int pt_fs_statfs_with_caller(const char *path, struct statfs *buf, const void *caller) {
    return pt_fs_statfs_with_caller_ex(path, buf, NULL, 0, caller);
}

PT_INTERPOSE(pt_getattrlist, getattrlist)
PT_INTERPOSE(pt_fgetattrlist, fgetattrlist)
PT_INTERPOSE(pt_getattrlistat, getattrlistat)
PT_INTERPOSE(pt_getattrlistbulk, getattrlistbulk)
PT_INTERPOSE(pt_setattrlist, setattrlist)
PT_INTERPOSE(pt_fsetattrlist, fsetattrlist)
PT_INTERPOSE(pt_setattrlistat, setattrlistat)
PT_INTERPOSE_WEAK_NAMED(pt_getdirentriesattr, pt_orig_getdirentriesattr, "getdirentriesattr")
PT_INTERPOSE(pt_pathconf, pathconf)
PT_INTERPOSE(pt_fpathconf, fpathconf)
