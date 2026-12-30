/// Exact finite transport workload shared by the caller and measurement controller.
pub const Work = enum {
    single,
    batch,
    region,
    fd_duplicate,
    fd_move,

    /// Number of measured batches.
    pub fn rounds(w: Work) usize {
        return switch (w) {
            .single => 2000,
            .batch, .region => 400,
            .fd_duplicate, .fd_move => 300,
        };
    }
    /// Requests serviced by each batch.
    pub fn units(w: Work) usize {
        return switch (w) {
            .single => 1,
            .batch, .region => 64,
            .fd_duplicate, .fd_move => 24,
        };
    }
    /// Whether the workload uses borrowed or moved descriptors.
    pub fn fdWork(w: Work) bool {
        return w == .fd_duplicate or w == .fd_move;
    }
};
