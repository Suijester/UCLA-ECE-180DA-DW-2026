import mem_pkg::*;
import rv32_ooo_pkg::*;

// store queue (retired entries at the head are the store buffer)
//
// conservative disambiguation:
//   - entries are allocated at DISPATCH, in program order (one store per cycle)
//   - address + data are filled at ISSUE (any order), found by ROB tag
//   - age = position from the head (NOT rob_tag)
//   - store_forward raises sq_stall while any store older than a load has no
//     address yet, so a load never reads past an unknown store
//
// lifecycle of an entry:
//   dispatch (tail) -> issue fills address/data, completes to the ROB
//   -> retire (ROB head moved past it) -> drain to L1 from the head, in order
//   -> free on an L1 hit
//   a drain that misses L1 waits for the MSHR to fill the line, then retries
//   a mispredict frees every unretired entry with under_branch set
module store_queue (
    input logic clk,
    input logic rst_n,

    // dispatch (same shape as load_queue: one instruction per cycle)
    input logic disp_valid,                           // a store is dispatching
    input renamed_uop_t disp_inst,
    output logic disp_ready,                          // low when full (backend stalls dispatch)
    output st_ptr_t disp_st_ptr,                      // slot this store gets (store_sets, later)

    // issue (from address_gen): fill the entry with this ROB tag
    input logic issue_valid,
    output logic issue_ready,
    input rob_tag_t issue_rob_tag,
    input logic [XLEN-1:0] issue_word_addr,           // address_gen.word_addr
    input logic [3:0] issue_bytes_accessed,           // address_gen.bytes_accessed
    input logic [XLEN-1:0] issue_write_data,          // address_gen.store_data (copied into every lane)

    // the store filled this cycle (store_sets st_issue / violation training)
    output logic issue_done,                          // a store was filled this cycle
    output st_ptr_t issue_st_ptr,                     // its full SQ pointer, wrap bit included
    output logic [XLEN-1:0] issue_pc,                 // its PC (store_sets viol_store_pc)

    // completion to the ROB, valid/ready: held constant until comp_ready
    // (load_result packs execution_result_t with writeback_valid = 0)
    output logic comp_valid,
    input logic comp_ready,
    output rob_tag_t comp_rob_tag,
    output logic comp_under_branch,

    // retirement and branch recovery
    input rob_tag_t rob_head_tag,                     // be.rob_head_tag
    input logic br_resolve_valid,
    input logic br_mispredict,
    output logic [SQ_SIZE-1:0] sq_squash_mask,        // slots freed by this mispredict (store_sets)

    // forwarding view (to store_forward)
    output st_ptr_t sq_head,
    output st_ptr_t sq_tail,                          // a new load records this: its older stores are head..tail-1
    output logic [SQ_SIZE-1:0] sq_valid,
    output logic [SQ_SIZE-1:0] sq_addr_valid,         // address/data filled at issue
    output logic [XLEN-1:0] sq_word_addr [SQ_SIZE],
    output logic [3:0] sq_bytes_accessed [SQ_SIZE],
    output logic [XLEN-1:0] sq_write_data [SQ_SIZE],

    // drain request to L1 (memory_top drives l1_cache req_* with req_is_store = 1)
    output logic drain_valid,
    input logic drain_ready,                          // l1_cache req_ready, and the L1 port arbiter picked us
    output logic [XLEN-1:0] drain_word_addr,          // -> req_word_addr
    output logic [3:0] drain_bytes_accessed,          // -> req_bytes_accessed
    output logic [XLEN-1:0] drain_write_data,         // -> req_write_data
    output st_idx_t drain_st_id,                      // -> req_st_id

    // drain response from L1 (memory_top passes l1_cache resp_* when resp_is_store = 1)
    input logic drain_resp_valid,
    input logic drain_resp_hit,
    input st_idx_t drain_resp_st_id,

    // line filled by an MSHR (mshr_file wake_*): a store that missed can retry
    input logic wake_valid,
    input line_addr_t wake_line_addr,

    // status
    output logic sq_empty,                            // feeds be.busy: retired stores not yet in L1
    output logic sq_full
);


    localparam int SQ_IDX_BITS = $clog2(SQ_SIZE);

    // per-field storage (flops: valid/retired/under_branch change every cycle
    // and are read in parallel, like l1_valid in l1_cache)
    logic [SQ_SIZE-1:0] sq_retired;
    logic [SQ_SIZE-1:0] sq_under_branch; // set at dispatch, cleared at branch resolve
    rob_tag_t sq_rob_tag [SQ_SIZE];
    logic [XLEN-1:0] sq_pc [SQ_SIZE];                 // saved at dispatch, reported at issue

    // pointers: one extra wrap bit above the index
    //   empty: head == tail      full: same index, different wrap bit
    st_ptr_t head, tail; // head = oldest entry, tail = next free entry (dispatch writes to tail)
    st_idx_t head_idx, tail_idx;

    assign head_idx = head[SQ_IDX_BITS-1:0];
    assign tail_idx = tail[SQ_IDX_BITS-1:0];

    assign sq_empty = (head == tail);
    assign sq_full = (head_idx == tail_idx) && (head[SQ_IDX_BITS] != tail[SQ_IDX_BITS]);

    assign sq_head = head;
    assign sq_tail = tail;

    // ---------------------------------------------------------------------
    // branch resolve (the core allows one unresolved branch -> one bit per entry)
    // ---------------------------------------------------------------------
    logic br_squash, br_correct;
    assign br_squash = br_resolve_valid && br_mispredict;
    assign br_correct = br_resolve_valid && !br_mispredict;

    // squashed: unretired entries younger than the branch
    always_comb begin : SQ_FIND_SQUASHED
        for (int i = 0; i < SQ_SIZE; i++)
            sq_squash_mask[i] = br_squash && sq_valid[i] && sq_under_branch[i] && !sq_retired[i];
    end

    // squashed entries are always the youngest block right before the tail,
    // so the new tail = head + number of surviving entries
    st_ptr_t survivors;
    assign survivors = st_ptr_t'($countones(sq_valid & ~sq_squash_mask));

    // ---------------------------------------------------------------------
    // dispatch: take the tail entry, address not known yet, not retired, store's ROB tag saved, tail moves back one seat
    //   (a store on the mispredicted path arriving with the squash is dropped)
    // ---------------------------------------------------------------------
    logic disp_fire, disp_keep, disp_under_branch; // disp_keep = disp_fire && not squashed this cycle 
    st_ptr_t disp_ptr;
    st_idx_t disp_idx;

    assign disp_under_branch = disp_inst.under_unresolved_branch;
    assign disp_ready = !sq_full; // seat is free 
    assign disp_fire = disp_valid && disp_ready;       // store wants to dispatch and the SQ has a free seat
    assign disp_keep = disp_fire && !(br_squash && disp_under_branch);
    assign disp_ptr = br_squash ? (head + survivors) : tail;    // its seat = back of the line 
    assign disp_idx = disp_ptr[SQ_IDX_BITS-1:0];
    assign disp_st_ptr = disp_ptr;

    // ---------------------------------------------------------------------
    // issue: find the entry with this ROB tag and fill its address and data
    //   accepted only if the completion register is free (or being emptied)
    // ---------------------------------------------------------------------
    logic issue_found;
    st_idx_t issue_idx;

    always_comb begin : SQ_FIND_ISSUE
        issue_found = 1'b0;
        issue_idx = '0;
        for (int i = 0; i < SQ_SIZE; i++) begin      //checks all 8 spots in the store queue to find the one with the matching ROB tag
            if (sq_valid[i] && !sq_addr_valid[i] && (sq_rob_tag[i] == issue_rob_tag)) begin //found the entry with the matching ROB tag
                issue_found = 1'b1;
                issue_idx = st_idx_t'(i);
            end
        end
    end

    logic issue_fire, issue_keep; // issue_keep = issue_fire && not squashed this cycle
    assign issue_ready = issue_found && (!comp_valid || comp_ready);    // only accept if the completion register is free (or being emptied)
    assign issue_fire = issue_valid && issue_ready;         // a store is being filled this cycle
    assign issue_keep = issue_fire && !sq_squash_mask[issue_idx];   // squashed this cycle: drop it

    // report the filled store: the wrap bit can't come from issue_idx alone,
    // so rebuild the full pointer as head + the entry's distance from the head
    assign issue_done = issue_keep;     // a store was filled this cycle
    assign issue_st_ptr = head + st_ptr_t'(st_idx_t'(issue_idx - head_idx));        // its full SQ pointer, wrap bit included
    assign issue_pc = sq_pc[issue_idx];

    // ---------------------------------------------------------------------
    // completion: registered, held until load_result takes it
    // ---------------------------------------------------------------------
    logic comp_fire;
    assign comp_fire = comp_valid && comp_ready;

    // ---------------------------------------------------------------------
    // Retirement stage: a store has retired once the ROB head has moved past it
    //   rob_tag_distance(head, store) = 0          store is at the head, not retired
    //                                 1..16         head is past it -> retired
    //                                 larger        store is still ahead of the head
    //   checked every cycle and latched, so a later tag wrap can't undo it
        //   (the ROB only retires completed stores, so a retired entry is always filled)
    // ---------------------------------------------------------------------
    logic [SQ_SIZE-1:0] retire_now;
    rob_tag_flat_t head_dist [SQ_SIZE];


    always_comb begin : SQ_RETIRE_DETECT
        for (int i = 0; i < SQ_SIZE; i++) begin
            head_dist[i] = rob_tag_distance(rob_head_tag, sq_rob_tag[i]);       
            //calcualte the distance between the head and the store's ROB tag
            // a store is retired if its ROB tag is older than the head's ROB tag (distance > 0) 
            // and the distance is less than or equal to the number of entries in the
            retire_now[i] = sq_valid[i] && sq_addr_valid[i] && !sq_retired[i]
                         && (head_dist[i] != '0)
                         && (head_dist[i] <= rob_tag_flat_t'(ROB_ENTRY_COUNT));
        end
    end

    // ---------------------------------------------------------------------
    //Drain: only the HEAD entry, only once retired, one request at a time
    //   drain_pending : request accepted by L1, waiting for its response
    //   wait_wake     : L1 missed (it sent the line to an MSHR, write-allocate);
    //                   wait for that line to be filled, then send the store again
    // ---------------------------------------------------------------------
    logic drain_pending, wait_wake, wake_seen;
    logic drain_fire, drain_hit, drain_miss, head_wake;

    line_addr_t head_line;
    assign head_line = sq_word_addr[head_idx][XLEN-1:OFFSET_BITS];

    assign drain_valid = sq_valid[head_idx] && sq_retired[head_idx] && !drain_pending && !wait_wake;
    assign drain_word_addr = sq_word_addr[head_idx];
    assign drain_bytes_accessed = sq_bytes_accessed[head_idx];
    assign drain_write_data = sq_write_data[head_idx];
    assign drain_st_id = head_idx;

    assign drain_fire = drain_valid && drain_ready;
    assign drain_hit = drain_pending && drain_resp_valid && drain_resp_hit && (drain_resp_st_id == head_idx);
    assign drain_miss = drain_pending && drain_resp_valid && !drain_resp_hit && (drain_resp_st_id == head_idx);
    assign head_wake = wake_valid && (wake_line_addr == head_line);

    
    // payload storage
    // fill in the entry at disp_idx at dispatch, then fill its address/data at issue_idx at issue
    always_ff @(posedge clk) begin : SQ_PAYLOAD
        if (disp_keep) begin        // at Dispatch stage
            sq_rob_tag[disp_idx] <= disp_inst.rob_tag;      //remember the ROB tag for issue and retirement
            sq_pc[disp_idx] <= disp_inst.decoded.pc;
        end
        if (issue_keep) begin      // at Issue stage
            sq_word_addr[issue_idx] <= issue_word_addr;
            sq_bytes_accessed[issue_idx] <= issue_bytes_accessed;
            sq_write_data[issue_idx] <= issue_write_data;
        end
    end

    // ---------------------------------------------------------------------
    // Control state: sequential logic for head/tail pointers, valid/retired/under_branch bits, and completion register
    // ---------------------------------------------------------------------
    always_ff @(posedge clk) begin : SQ_CONTROL
        if (!rst_n) begin
            head <= '0;
            tail <= '0;
            sq_valid <= '0;
            sq_addr_valid <= '0;
            sq_retired <= '0;
            sq_under_branch <= '0;
            comp_valid <= 1'b0;
            comp_rob_tag <= '0;
            comp_under_branch <= 1'b0;
            drain_pending <= 1'b0;
            wait_wake <= 1'b0;
            wake_seen <= 1'b0;
        end else begin
            // 1. mark newly retired entries
            for (int i = 0; i < SQ_SIZE; i++) begin
                if (retire_now[i]) sq_retired[i] <= 1'b1;
            end

            // 2. branch resolve
            if (br_squash) begin        //on wrong path --> need to erase all the stores that are younger than the branch
                sq_valid <= sq_valid & ~sq_squash_mask;
                tail <= head + survivors;
            end
            if (br_correct) begin       //guess was corect
                sq_under_branch <= '0;
            end

            // 3. dispatch (after the squash so it lands at the rolled-back tail)
            if (disp_keep) begin
                sq_valid[disp_idx] <= 1'b1; //seat taken
                sq_addr_valid[disp_idx] <= 1'b0;    // address/data not known yet
                sq_retired[disp_idx] <= 1'b0;   // not retired yet
                sq_under_branch[disp_idx] <= disp_under_branch && !br_correct;  // set if the store is on the mispredicted path, cleared at branch resolve
                tail <= disp_ptr + 1'b1;        // next free entry
            end

            // 4. issue: address/data are now known
            if (issue_keep) begin
                sq_addr_valid[issue_idx] <= 1'b1;
            end

            // 5. Completion Stage: valid/ready handshake, held until load_result takes it,
            //    except that a branch resolve updates it like load_queue's held result:
            //    a mispredict drops a squashed store's completion, a correct resolve
            //    clears comp_under_branch
            if (issue_keep) begin 
                comp_valid <= 1'b1;         //done message 
                comp_rob_tag <= issue_rob_tag; //specifies which store is done 
                comp_under_branch <= sq_under_branch[issue_idx] && !br_correct; // set if the store is on the mispredicted path, cleared at branch resolve
            end else if (comp_fire) begin
                comp_valid <= 1'b0;
            end else if (comp_valid && br_squash && comp_under_branch) begin
                comp_valid <= 1'b0;                       // its store was squashed: drop it
            end else if (comp_valid && br_correct) begin
                comp_under_branch <= 1'b0;                // its branch resolved correctly
            end

            // 6. Drain handshake with L1 (store is written to L1
            if (drain_fire) drain_pending <= 1'b1;

            if (drain_hit) begin //written --> entry free to be reused, so mark it invalid and move the head pointer forward
                sq_valid[head_idx] <= 1'b0;
                head <= head + 1'b1;
                drain_pending <= 1'b0;
            end

            
            if (drain_fire) begin //order is accepted 
                wake_seen <= head_wake;
            end else if (drain_pending && head_wake) begin
                wake_seen <= 1'b1;
            end

           
            if (drain_miss) begin   //does not have that line --> MSHR fetching it --> wait for the MSHR to fill the line, then send the store again
                drain_pending <= 1'b0;
                wait_wake <= !(wake_seen || head_wake);
                wake_seen <= 1'b0;
            end else if (wait_wake && head_wake) begin
                wait_wake <= 1'b0;
            end

            if (drain_hit) begin
                wake_seen <= 1'b0;
            end
        end
    end

endmodule
