struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

// `x;` moves x into a temporary that is dropped at once.
fn main() {
    let x = D { id: 1 };
    let y = D { id: 2 };
    x;
    println!("{}", 0);
}
