// Panics on overflow (exit status 134 with -C panic=abort).
struct D {
    v: u8,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.v);
    }
}

fn main() {
    let d = D { v: 200 };
    println!("{}", d.v);
    let e = d.v + 100;
    println!("{}", e);
}
