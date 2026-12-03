import mem_pkg::*;
import rv32_ooo_pkg::*;

// forward & merge (store-to-load forwarding)
//
// For each byte a load needs: take it from the YOUNGEST store that is OLDER
// than the load, has the same word address, and writes that byte. Bytes with
// no such store come back as 0; load_queue merges them with its own L1 data
// using fwd_bytes_from_store.
//
// Purely combinational, built as parallel steps:
//   1. OLDER_MASK       : which SQ slots are older than the load RULE 1
//   2. FIND_BYTE_MATCHES: which slots write each byte the load needs
//   3. YOUNGEST_SELECT  : per byte, the matching slot closest to the load
//   4. sq_stall         : an older store has no address yet -> the load waits
//
// Age: a load records the SQ tail when it is allocated (ld_sq_tail). Slots
// from the SQ head up to that tail are older than the load. A slot's age is
// its distance from the head (0 = oldest).
//
// Store data from address_gen is copied into every byte lane, so byte b of a
// store is always sq_write_data[i][8*b +: 8].

module store_forward (
    //the load
    input logic [XLEN-1:0] ld_word_addr,              // address_gen.word_addr
    input logic [3:0] ld_bytes_accessed,              // address_gen.bytes_accessed
    input st_ptr_t ld_sq_tail,                        // SQ tail when the load was allocated

    // store queue view: store_queue sq_* outputs
    input st_ptr_t sq_head,
    input logic [SQ_SIZE-1:0] sq_valid,
    input logic [SQ_SIZE-1:0] sq_addr_valid,          // store's address/data filled at issue
    input logic [XLEN-1:0] sq_word_addr [SQ_SIZE],      // address_gen.word_addr of each store
    input logic [3:0] sq_bytes_accessed [SQ_SIZE],      // address_gen.bytes_accessed of each store
    input logic [XLEN-1:0] sq_write_data [SQ_SIZE],     // data from address_gen, copied into every byte lane

    // result (to load_queue)
    output logic [XLEN-1:0] fwd_data,
    output logic [3:0] fwd_bytes_from_store,          // which bytes came from a store
    output logic fwd_all_from_store,                  // every needed byte forwarded: cache not needed

    // conservative disambiguation: an older store has no address yet, so the
    // load can't tell whether it depends on it -> the load must wait
    output logic sq_stall
);

    localparam int SQ_IDX_BITS = $clog2(SQ_SIZE);

    st_idx_t head_idx;      // SQ head index (0..SQ_SIZE-1)
    assign head_idx = sq_head[SQ_IDX_BITS-1:0];       

    st_ptr_t ld_age;
    assign ld_age = ld_sq_tail - sq_head;     //RULE 1: how many stores are older than the load 

    // 1. which slots are older than the load
    logic [SQ_SIZE-1:0] older;

    //combinational logic to determine which store queue slots are older than the load
    // RULE 1
    always_comb begin : OLDER_MASK
        st_idx_t slot_age;      //position of slot relative to the head
        for (int i = 0; i < SQ_SIZE; i++) begin
            slot_age = st_idx_t'(i) - head_idx;        //how far seat i is from the head (0 = oldest)
            older[i] = sq_valid[i] && (st_ptr_t'(slot_age) < ld_age);       //within the first ld_age slots from the head, and valid
        end
    end
    //output: 8 bit older mask, one bit per SQ slot, 1 = older than the load and valid, 0 = younger or invalid


    // 2. which older slots write each byte the load needs
    logic [3:0] byte_match [SQ_SIZE];

    //combinational logic to determine which older store queue slots write each byte the load needs
    // RULE 2: for each byte the load needs, does this store write it?
    always_comb begin : FIND_BYTE_MATCHES
        for (int i = 0; i < SQ_SIZE; i++) begin     //go through every seat 
            for (int b = 0; b < 4; b++) begin       //go through every byte of the load 
                byte_match[i][b] = older[i] && sq_addr_valid[i]         //confirm Rule 1: older than the load and has a valid address
                                && (sq_word_addr[i] == ld_word_addr)    // real address match 
                                && sq_bytes_accessed[i][b]              //check that store writes b 
                                && ld_bytes_accessed[b];                 //check that load reads b   
            end
        end
    end

    //Rule 3: for each byte the load needs, select the YOUNGEST store that writes it
    always_comb begin : YOUNGEST_SELECT
        st_idx_t slot;          // position of slot relative to the head
        fwd_data = '0;          // start: nothing forwarded 
        fwd_bytes_from_store = '0;

        for (int a = 0; a < SQ_SIZE; a++) begin
            slot = head_idx + st_idx_t'(a);
            for (int b = 0; b < 4; b++) begin           // for each byte the load needs, check if this slot writes it
                if (byte_match[slot][b]) begin          // this slot is older than the load, has a valid address, and writes byte b
                    fwd_data[8*b +: 8] = sq_write_data[slot][8*b +: 8];
                    fwd_bytes_from_store[b] = 1'b1;
                end
            end
        end
        fwd_all_from_store = ((fwd_bytes_from_store & ld_bytes_accessed) == ld_bytes_accessed);         // every byte the load needs was forwarded from a store, so the cache is not needed
    end

    // RULE 4: stall while any older store's address is still unknown (safety rule) 
    assign sq_stall = |(older & ~sq_addr_valid);

endmodule