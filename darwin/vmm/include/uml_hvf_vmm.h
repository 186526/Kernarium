/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef UML_HVF_VMM_H
#define UML_HVF_VMM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Positive API failures, returned negated. A run that ends without an error
 * returns 0 and reports how the guest ended through its out parameter. */
enum uml_hvf_error {
	UML_HVF_VMM_OK = 0,
	UML_HVF_VMM_INVALID_ARGUMENT = 1,
	UML_HVF_VMM_OUT_OF_MEMORY = 2,
	UML_HVF_VMM_UNSUPPORTED = 3,
	UML_HVF_VMM_RUNTIME_ERROR = 4,
};

/* How the guest of a run ended. */
enum uml_hvf_run_end_kind {
	UML_HVF_RUN_END_POWER_OFF = 0,
	UML_HVF_RUN_END_RESTART = 1,
	UML_HVF_RUN_END_STOPPED = 2,
	UML_HVF_RUN_END_FAILED = 3,
};

/* One guest image, served to the guest under the device name it carries. */
struct uml_hvf_block_image {
	const char *name;
	const char *path;
	/* UML_HVF_BLOCK_IMAGE_READ_ONLY when the guest may read the image but
	 * not write it. A caller that leaves this zero keeps the earlier
	 * behaviour, where every image is writable. */
	uint64_t flags;
};

/* `struct uml_hvf_block_image.flags`: the guest may read the image and the
 * device refuses every write into it. */
#define UML_HVF_BLOCK_IMAGE_READ_ONLY (UINT64_C(1) << 0)

/* Copied by the create call. Every string and the two arrays remain valid
 * only for the duration of that call. */
struct uml_hvf_config {
	uint64_t guest_ram_bytes;
	uint32_t vcpu_count;
	/* The kernel artifact to load. Required. */
	const char *kernel_path;
	/* The device tree to place, or NULL to have the monitor write one. */
	const char *fdt_path;
	/* One listening socket path per vhost-user device. */
	const char *const *device_sockets;
	size_t device_socket_count;
	const struct uml_hvf_block_image *block_images;
	size_t block_image_count;
	/* How long a stop request waits for the vCPUs to leave the guest. */
	uint64_t stop_timeout_millis;
};

/* The monitor for one guest. */
struct uml_hvf_vmm;

/* Creates a monitor and writes it to *result on success. */
int uml_hvf_vmm_create(const struct uml_hvf_config *config,
		       struct uml_hvf_vmm **result);

/* Runs the guest until it ends and, when end is not NULL, reports how. At
 * most one run may be active on a monitor. */
int uml_hvf_vmm_run(struct uml_hvf_vmm *monitor,
		    enum uml_hvf_run_end_kind *end);

/* Ends an active run. May be called from another thread while one runs. */
int uml_hvf_vmm_stop(struct uml_hvf_vmm *monitor);

/* Releases the monitor. Must not overlap another call on the same handle. */
void uml_hvf_vmm_destroy(struct uml_hvf_vmm *monitor);

#ifdef __cplusplus
}
#endif

#endif /* UML_HVF_VMM_H */
