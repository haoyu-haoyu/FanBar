// Internal-SSD health via the NVMe SMART user client.
//
// Written in C because the interface is COM-style (IOCFPlugIn + a vtable of
// function pointers), which Swift cannot call without a great deal of ceremony.
//
// Note this is a LABELLED source. The alternative — guessing which of the 148
// unlabelled T* SMC keys is the drive — is not viable: the Linux SMC hwmon
// driver states the FourCCs "are almost random" and differ between two Macs with
// the same SoC, which is why it reads them from a per-model device tree instead.

#ifndef FANBAR_NVME_H
#define FANBAR_NVME_H

#include <stdbool.h>
#include <stdint.h>

typedef struct {
    double  temperatureC;      // NVMe reports kelvin; converted here
    uint8_t percentageUsed;    // share of rated endurance consumed
    uint8_t availableSpare;
    uint64_t dataUnitsWritten; // 1 unit = 512000 bytes
    uint64_t powerOnHours;
    uint64_t unsafeShutdowns;
    uint64_t mediaErrors;
    uint8_t criticalWarning;
} FBDriveHealth;

/// Returns true when the internal drive answered. Needs no privileges.
bool fb_read_drive_health(FBDriveHealth *out);

#endif
