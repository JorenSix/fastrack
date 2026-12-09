// Ordered recycling of USB output slots. Used only on the USB serial queue.
#pragma once

#include <stdbool.h>
#include <stdint.h>

#define FTP_OUTPUT_MAX_SLOTS 32

typedef struct {
    unsigned slots, endpoints, next;
    uint8_t completed[FTP_OUTPUT_MAX_SLOTS];
} ftp_output_queue;

static inline void ftp_output_init(ftp_output_queue *q, unsigned slots, unsigned endpoints)
{
    *q = (ftp_output_queue){ .slots = slots, .endpoints = endpoints };
}

static inline void ftp_output_complete(ftp_output_queue *q, unsigned slot, unsigned endpoint)
{
    q->completed[slot] |= (uint8_t)(1u << endpoint);
}

static inline bool ftp_output_ready(const ftp_output_queue *q)
{
    return q->completed[q->next] == (1u << q->endpoints) - 1;
}

static inline void ftp_output_advance(ftp_output_queue *q)
{
    q->completed[q->next] = 0;
    q->next = (q->next + 1) % q->slots;
}
