struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

// Overflow panics (overflow checks are on); a panic aborts, nothing is dropped.
fn main() {
    let d = D { id: 1 };
    let x: u8 = 250;
    println!("{}", x + 5);
    println!("{}", x + 6);
}
