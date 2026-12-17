struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

// Shadowing hides a variable but does not drop it.
fn main() {
    let x = D { id: 1 };
    let x = D { id: 2 };
    println!("{}", x.id);
}
