#[derive(Clone, Debug)]
pub struct Replay {
    pub p1: Vec<u8>,
    pub p2: Vec<u8>,
}

pub fn solve_cartridge(_rom: &[u8], _max_frames: usize, _beam_width: usize) -> Option<Replay> {
    None
}
