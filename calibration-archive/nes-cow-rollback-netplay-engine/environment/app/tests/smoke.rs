use std::fs;
use nes_rt::{Nes, PIXELS};

#[test]
fn boots_nrom_and_mmc3_fixtures() {
    for rel in ["fixtures/boot_nrom.nes", "fixtures/mmc3_split.nes"] {
        let rom = fs::read(rel).expect("fixture present");
        let mut nes = Nes::new(&rom).expect("valid rom");
        assert_eq!(nes.bus.cycles, 8);
        for _ in 0..10 {
            nes.run_frame();
            nes.audio().clear();
        }
        assert_eq!(nes.frame().len(), PIXELS);
        assert!(nes.frame().iter().any(|&px| px != 0));
    }
}
